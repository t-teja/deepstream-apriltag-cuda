import sys, os
import gi
gi.require_version('Gst', '1.0')
from gi.repository import Gst, GLib

uri        = sys.argv[1]
sink_name  = "sink_0"

Gst.init(None)
pipeline = Gst.Pipeline()

def make(element, name):
    el = Gst.ElementFactory.make(element, name)
    assert el, f"Could not create {element}"
    pipeline.add(el)
    return el

mux      = make("nvstreammux", "mux")
apriltag = make("nvdsapriltagcuda", "apriltag")
osd      = make("nvdsosd", "osd")
sink     = make("fakesink", "sink")

mux.set_property("batch-size", 1)
mux.set_property("width", 1920)
mux.set_property("height", 1080)
mux.set_property("batched-push-timeout", 40000)
mux.set_property("live-source", True)
apriltag.set_property("detection-interval", 3)
sink.set_property("sync", False)

mux.link(apriltag)
apriltag.link(osd)
osd.link(sink)

src     = make("rtspsrc",        "src")
depay   = make("rtph264depay",   "depay")
parse   = make("h264parse",      "parse")
decoder = make("nvv4l2decoder",  "decoder")
conv    = make("nvvideoconvert", "conv")
caps_el = make("capsfilter",     "caps")
queue   = make("queue",          "queue")

caps_el.set_property("caps", Gst.Caps.from_string(
    "video/x-raw(memory:NVMM),format=RGBA"))
src.set_property("location", uri)
src.set_property("latency", 0)
src.set_property("protocols", 0x1)
queue.set_property("max-size-buffers", 1)
queue.set_property("max-size-time", 0)
queue.set_property("max-size-bytes", 0)

depay.link(parse)
parse.link(decoder)
decoder.link(conv)
conv.link(caps_el)
caps_el.link(queue)

mux_sinkpad = mux.request_pad_simple("sink_0")
queue.get_static_pad("src").link(mux_sinkpad)

def on_rtspsrc_pad(src_el, pad, d=depay):
    if not pad.get_name().startswith("recv_rtp_src"):
        return
    sinkpad = d.get_static_pad("sink")
    if not sinkpad.is_linked():
        pad.link(sinkpad)

src.connect("pad-added", on_rtspsrc_pad)

loop = GLib.MainLoop()
bus = pipeline.get_bus()
bus.add_signal_watch()

def on_message(bus, msg):
    if msg.type == Gst.MessageType.ERROR:
        err, dbg = msg.parse_error()
        print(f"ERROR: {err}\n{dbg}")
        loop.quit()
    elif msg.type == Gst.MessageType.EOS:
        loop.quit()

bus.connect("message", on_message)
pipeline.set_state(Gst.State.PLAYING)

try:
    loop.run()
finally:
    pipeline.set_state(Gst.State.NULL)