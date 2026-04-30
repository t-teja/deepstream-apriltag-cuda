cmake_minimum_required(VERSION 3.8)
project(apriltag_fifo_tf)

find_package(ament_cmake REQUIRED)
find_package(rclcpp REQUIRED)
find_package(geometry_msgs REQUIRED)
find_package(tf2 REQUIRED)
find_package(tf2_ros REQUIRED)
find_package(OpenCV REQUIRED)
find_package(nlohmann_json REQUIRED)

add_executable(apriltag_fifo_tf_node src/apriltag_fifo_tf_node.cpp)
target_link_libraries(apriltag_fifo_tf_node ${OpenCV_LIBS} nlohmann_json::nlohmann_json)
ament_target_dependencies(apriltag_fifo_tf_node rclcpp geometry_msgs tf2 tf2_ros)

install(TARGETS
  apriltag_fifo_tf_node
  DESTINATION lib/${PROJECT_NAME}
)

install(DIRECTORY
  config
  launch
  DESTINATION share/${PROJECT_NAME}
)

ament_package()
