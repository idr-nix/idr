# HTTP/2 flow control windows of the connections that clients upload over,
# where Envoy takes them: a client sends at most one stream window per round
# trip, and with a 64 KiB window an upload from 20 ms away is four times
# slower than without Envoy, and from 100 ms seven times. These upload as
# fast as Envoy's defaults.
{
  initial_stream_window_size = 1048576;
  initial_connection_window_size = 4194304;
}
