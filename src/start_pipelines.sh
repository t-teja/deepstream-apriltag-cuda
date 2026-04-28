#!/bin/bash
# Launches one pipeline_single.py process per camera ID.
# Camera IDs map to the last octet in 10.1.2.<ID>.
# Each process writes AprilTag detections to /tmp/apriltag_detections_camera_<ID>.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE="$SCRIPT_DIR/pipeline_single.py"
RTSP_PORT=8554
RTSP_PATH="h264"
PIDS=()

cleanup() {
    echo ""
    echo "Shutting down all camera pipelines..."
    for pid in "${PIDS[@]}"; do
        kill "$pid" 2>/dev/null
    done
    wait
    echo "All pipelines stopped."
    exit 0
}

trap cleanup SIGINT SIGTERM

CAM_IDS_INPUT="${CAM_IDS:-}"
if [ "$#" -gt 0 ]; then
    CAM_IDS_INPUT="$*"
fi

if [ -z "$CAM_IDS_INPUT" ]; then
    CAM_IDS_INPUT="2 3"
fi

CAM_IDS_NORMALIZED="$(echo "$CAM_IDS_INPUT" | tr ',;' '  ')"

echo "Launching camera pipelines for IDs: $CAM_IDS_NORMALIZED"
echo ""

for cam_id in $CAM_IDS_NORMALIZED; do
    if ! [[ "$cam_id" =~ ^[0-9]+$ ]]; then
        echo "Skipping invalid camera id: '$cam_id' (must be numeric)"
        continue
    fi

    IP="10.1.2.$cam_id"
    CAMERA_NAME="camera_$cam_id"
    URI="rtsp://$IP:$RTSP_PORT/$RTSP_PATH"
    FIFO="/tmp/apriltag_detections_$CAMERA_NAME"

    echo "  [$CAMERA_NAME] $URI -> $FIFO"
    CAMERA_ID="$CAMERA_NAME" python3 "$PIPELINE" "$URI" &
    PIDS+=($!)
done

if [ "${#PIDS[@]}" -eq 0 ]; then
    echo "No valid camera IDs provided. Exiting."
    exit 1
fi

echo ""
echo "All $((${#PIDS[@]})) pipelines started. Press Ctrl+C to stop."
echo ""

# Wait for all child processes
wait
