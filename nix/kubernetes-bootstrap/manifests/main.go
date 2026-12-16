// Decode public manifests at build time with the same scalar semantics as kubectl.
package main

import (
	"encoding/json"
	"io"
	"log"
	"os"

	"k8s.io/apimachinery/pkg/util/yaml"
)

func main() {
	if len(os.Args) != 2 {
		log.Fatal("expected one manifest file")
	}
	file, err := os.Open(os.Args[1])
	if err != nil {
		log.Fatal(err)
	}
	defer file.Close()
	decoder := yaml.NewYAMLOrJSONDecoder(file, 4096)
	docs := []json.RawMessage{}
	for {
		var doc json.RawMessage
		err := decoder.Decode(&doc)
		if err == io.EOF {
			break
		}
		if err != nil {
			log.Fatalf("%s: %v", file.Name(), err)
		}
		docs = append(docs, doc)
	}
	if err := json.NewEncoder(os.Stdout).Encode(docs); err != nil {
		log.Fatal(err)
	}
}
