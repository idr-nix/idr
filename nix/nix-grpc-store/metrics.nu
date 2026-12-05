# Keeps nix-grpc-daemon's metrics in a file, which the mesh copies to
# node-exporter's textfile directory, every 15 seconds. A daemon that does not
# answer leaves no file, rather than old numbers.

def main [url: string, file: path] {
  let draft = $"($file).new"
  loop {
    try {
      http get --raw --max-time 5sec $url | save --force --raw $draft
      mv --force $draft $file
    } catch {
      rm --force $draft $file
    }
    sleep 15sec
  }
}
