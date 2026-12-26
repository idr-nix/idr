// Build inside each worker's Go module to use its own configuration and
// Redis client, including TLS and Sentinel discovery.
package main

import (
	"context"
	"fmt"
	"os"

	"github.com/livekit/protocol/redis"
	goredis "github.com/redis/go-redis/v9"
	"gopkg.in/yaml.v3"
)

// Sentinel announces the primary on each connection. The mesh already
// reports transitions of the probe.
type quiet struct{}

func (quiet) Printf(context.Context, string, ...any) {}

func main() {
	if len(os.Args) != 3 {
		os.Exit(2)
	}
	body, err := os.ReadFile(os.Args[2])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	switch os.Args[1] {
	case "validate":
		// Only the build's placeholder configuration can go into errors.
		if err := validate(body); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	case "redis":
		var conf struct {
			Redis redis.RedisConfig `yaml:"redis"`
		}
		if err := yaml.Unmarshal(body, &conf); err != nil {
			os.Exit(1)
		}
		// GetRedisClient returns only after a successful PING.
		goredis.SetLogger(quiet{})
		client, err := redis.GetRedisClient(&conf.Redis)
		if err != nil {
			os.Exit(1)
		}
		client.Close()
	default:
		os.Exit(2)
	}
}
