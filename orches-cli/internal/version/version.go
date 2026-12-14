package version

// Version is aligned with Afield v3 releases and can be overridden at build time via:
//   go build -ldflags "-X github.com/chenyynx/afield/orches-cli/internal/version.Version=3.0.0"
var Version = "3.0.0-beta.6"
