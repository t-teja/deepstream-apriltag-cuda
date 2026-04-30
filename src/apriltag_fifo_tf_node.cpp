#include <fcntl.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <fstream>
#include <memory>
#include <optional>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

#include <opencv2/calib3d.hpp>
#include <opencv2/core.hpp>
#include <rclcpp/rclcpp.hpp>
#include <geometry_msgs/msg/transform_stamped.hpp>
#include <tf2/LinearMath/Matrix3x3.h>
#include <tf2/LinearMath/Quaternion.h>
#include <tf2_ros/transform_broadcaster.h>

#include <nlohmann/json.hpp>

using json = nlohmann::json;

class AprilTagFifoTfNode : public rclcpp::Node {
public:
  explicit AprilTagFifoTfNode(const rclcpp::NodeOptions &options)
      : Node("apriltag_fifo_tf_node", options), running_(true) {
    this->declare_parameter<std::string>("fifo_path", "/tmp/detections/apriltag_detections");
    this->declare_parameter<double>("tag_size_m", 0.162);
    this->declare_parameter<std::string>("default_camera_frame", "camera_0");
    this->declare_parameter<std::string>("child_frame_prefix", "tag");
    this->declare_parameter<std::vector<std::string>>(
        "camera_mappings",
        {
          "2:camera_front",
          "3:camera_back",
          "4:camera_left",
          "5:camera_right",
          "6:camera_fork_right",
          "7:camera_fork_left",
          "8:camera_fork_center",
        });
    this->declare_parameter<std::vector<double>>(
        "camera_matrix", {
          476.022327, 2.745516, 644.930645,
          0.0, 473.793085, 362.716387,
          0.0, 0.0, 1.0
        });
        this->declare_parameter<std::vector<double>>(
          "dist_coeffs", {-0.017052, -0.154646, 0.591033, -0.217337});
   
    fifo_path_ = this->get_parameter("fifo_path").as_string();
    tag_size_m_ = this->get_parameter("tag_size_m").as_double();
    default_camera_frame_ = this->get_parameter("default_camera_frame").as_string();
    child_frame_prefix_ = this->get_parameter("child_frame_prefix").as_string();

    parse_camera_mappings(this->get_parameter("camera_mappings").as_string_array());
    default_camera_matrix_ = read_camera_matrix("camera_matrix").value_or(
        cv::Matx33d(640.0, 0.0, 360.0, 0.0, 640.0, 360.0, 0.0, 0.0, 1.0));
    default_dist_coeffs_ = read_dist_coeffs("dist_coeffs").value_or(
        cv::Mat(std::vector<double>{0.0, 0.0, 0.0, 0.0, 0.0}).clone());
    default_dist_coeffs_ = default_dist_coeffs_.reshape(1, static_cast<int>(default_dist_coeffs_.total()));

    const double half = tag_size_m_ / 2.0;
    object_points_ = {
        cv::Point3d(-half, -half, 0.0),
        cv::Point3d(half, -half, 0.0),
        cv::Point3d(half, half, 0.0),
        cv::Point3d(-half, half, 0.0),
    };

    tf_broadcaster_ = std::make_unique<tf2_ros::TransformBroadcaster>(*this);
    reader_thread_ = std::thread(&AprilTagFifoTfNode::fifo_reader_loop, this);

    RCLCPP_INFO(this->get_logger(), "Reading detections from %s", fifo_path_.c_str());
  }

  ~AprilTagFifoTfNode() override {
    running_.store(false);
    if (reader_thread_.joinable()) {
      reader_thread_.join();
    }
  }

private:
  void parse_camera_mappings(const std::vector<std::string> &mappings) {
    for (const auto &item : mappings) {
      const auto pos = item.find(':');
      if (pos == std::string::npos) {
        RCLCPP_WARN(this->get_logger(), "Ignoring invalid camera mapping '%s'", item.c_str());
        continue;
      }
      const auto source = item.substr(0, pos);
      const auto target = item.substr(pos + 1);
      if (!source.empty() && !target.empty()) {
        camera_mapping_[source] = target;
      }
    }
  }

  std::optional<cv::Matx33d> read_camera_matrix(const std::string &param_name) {
    if (!this->has_parameter(param_name)) {
      return std::nullopt;
    }
    std::vector<double> values;
    if (!this->get_parameter(param_name, values) || values.size() != 9) {
      return std::nullopt;
    }
    return cv::Matx33d(
        values[0], values[1], values[2], values[3], values[4], values[5], values[6], values[7], values[8]);
  }

  std::optional<cv::Mat> read_dist_coeffs(const std::string &param_name) {
    if (!this->has_parameter(param_name)) {
      return std::nullopt;
    }
    std::vector<double> values;
    if (!this->get_parameter(param_name, values) || values.size() < 4) {
      return std::nullopt;
    }
    cv::Mat coeffs(values);
    return coeffs.clone();
  }

  std::pair<cv::Matx33d, cv::Mat> camera_params(const std::string &camera_frame) {
    const std::string matrix_key = "intrinsics." + camera_frame + ".camera_matrix";
    const std::string dist_key = "intrinsics." + camera_frame + ".dist_coeffs";

    const auto matrix = read_camera_matrix(matrix_key).value_or(default_camera_matrix_);
    auto dist = read_dist_coeffs(dist_key).value_or(default_dist_coeffs_);
    dist = dist.reshape(1, static_cast<int>(dist.total()));
    return {matrix, dist};
  }

  void fifo_reader_loop() {
    while (running_.load()) {
      const int fd = open(fifo_path_.c_str(), O_RDONLY | O_NONBLOCK);
      if (fd < 0) {
        RCLCPP_WARN_THROTTLE(
            this->get_logger(), *this->get_clock(), 3000, "FIFO does not exist yet: %s", fifo_path_.c_str());
        std::this_thread::sleep_for(std::chrono::milliseconds(300));
        continue;
      }

      std::string pending;
      char buffer[2048];
      while (running_.load()) {
        const ssize_t n = read(fd, buffer, sizeof(buffer));
        if (n > 0) {
          pending.append(buffer, static_cast<size_t>(n));
          size_t newline = 0;
          while ((newline = pending.find('\n')) != std::string::npos) {
            const std::string line = pending.substr(0, newline);
            pending.erase(0, newline + 1);
            if (!line.empty()) {
              handle_detection_line(line);
            }
          }
        } else if (n == 0) {
          std::this_thread::sleep_for(std::chrono::milliseconds(20));
        } else {
          std::this_thread::sleep_for(std::chrono::milliseconds(20));
        }
      }
      close(fd);
    }
  }

  void handle_detection_line(const std::string &line) {
    json detection;
    try {
      detection = json::parse(line);
    } catch (const std::exception &) {
      RCLCPP_WARN(this->get_logger(), "Skipping malformed JSON detection line");
      return;
    }

    const std::string camera_id = detection.value("camera_id", "");
    const int tag_id = detection.value("tag_id", -1);

    if (!detection.contains("corners") || !detection["corners"].is_array() || detection["corners"].size() != 4 ||
        tag_id < 0) {
      RCLCPP_WARN(this->get_logger(), "Skipping detection missing tag_id/corners");
      return;
    }

    std::vector<cv::Point2d> image_points;
    image_points.reserve(4);
    for (const auto &corner : detection["corners"]) {
      if (!corner.is_array() || corner.size() != 2) {
        RCLCPP_WARN(this->get_logger(), "Skipping detection with invalid corners format");
        return;
      }
      image_points.emplace_back(corner[0].get<double>(), corner[1].get<double>());
    }

    const auto mapping_it = camera_mapping_.find(camera_id);
    const std::string camera_frame = (mapping_it != camera_mapping_.end()) ? mapping_it->second : default_camera_frame_;

    cv::Vec3d rvec;
    cv::Vec3d tvec;
    const auto [camera_matrix, dist_coeffs] = camera_params(camera_frame);
    const bool success =
        cv::solvePnP(object_points_, image_points, camera_matrix, dist_coeffs, rvec, tvec, false, cv::SOLVEPNP_IPPE_SQUARE);
    if (!success) {
      RCLCPP_WARN(this->get_logger(), "solvePnP failed for camera frame '%s'", camera_frame.c_str());
      return;
    }

    cv::Mat rot_mat_cv;
    cv::Rodrigues(rvec, rot_mat_cv);
    const cv::Matx33d rot_mat = rot_mat_cv;

    tf2::Matrix3x3 tf_rot(
        rot_mat(0, 0), rot_mat(0, 1), rot_mat(0, 2), rot_mat(1, 0), rot_mat(1, 1), rot_mat(1, 2), rot_mat(2, 0),
        rot_mat(2, 1), rot_mat(2, 2));
    tf2::Quaternion quat;
    tf_rot.getRotation(quat);

    geometry_msgs::msg::TransformStamped msg;
    msg.header.stamp = this->now();
    msg.header.frame_id = camera_frame;
    msg.child_frame_id = child_frame_prefix_ + "_" + std::to_string(tag_id);
    msg.transform.translation.x = tvec[0];
    msg.transform.translation.y = tvec[1];
    msg.transform.translation.z = tvec[2];
    msg.transform.rotation.x = quat.x();
    msg.transform.rotation.y = quat.y();
    msg.transform.rotation.z = quat.z();
    msg.transform.rotation.w = quat.w();

    tf_broadcaster_->sendTransform(msg);
  }

  std::atomic<bool> running_;
  std::thread reader_thread_;

  std::string fifo_path_;
  double tag_size_m_{0.162};
  std::string default_camera_frame_{"camera_0"};
  std::string child_frame_prefix_{"tag"};

  std::unordered_map<std::string, std::string> camera_mapping_;
  cv::Matx33d default_camera_matrix_;
  cv::Mat default_dist_coeffs_;
  std::vector<cv::Point3d> object_points_;

  std::unique_ptr<tf2_ros::TransformBroadcaster> tf_broadcaster_;
};

int main(int argc, char **argv) {
  rclcpp::init(argc, argv);
  rclcpp::NodeOptions options;
  options.allow_undeclared_parameters(true);
  options.automatically_declare_parameters_from_overrides(true);
  auto node = std::make_shared<AprilTagFifoTfNode>(options);
  rclcpp::spin(node);
  rclcpp::shutdown();
  return 0;
}
