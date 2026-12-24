package main

import (
	"flag"
	"fmt"
	"path/filepath"

	"github.com/crossplane/upjet/v2/pkg/pipeline"

	"github.com/wildbitca/provider-upjet-cloudflare/config"
	"github.com/wildbitca/provider-upjet-cloudflare/internal/mtlsgen"
	"github.com/wildbitca/provider-upjet-cloudflare/internal/workerartifactgen"
)

func main() {
	workerReferencesOnly := flag.Bool("worker-references-only", false, "extend Worker certificate references after angryjet runs")
	flag.Parse()
	rootDir := flag.Arg(0)
	if rootDir == "" {
		panic("root directory is required to be given as argument")
	}
	absRootDir, err := filepath.Abs(rootDir)
	if err != nil {
		panic(fmt.Sprintf("cannot calculate the absolute path with %s", rootDir))
	}
	if *workerReferencesOnly {
		if err := mtlsgen.ExtendWorkerReferences(absRootDir); err != nil {
			panic(err)
		}
		return
	}
	workerartifactgen.Configure()
	pipeline.Run(config.GetProvider(), config.GetProviderNamespaced(), absRootDir)
	if err := mtlsgen.ExtendCertificate(absRootDir); err != nil {
		panic(err)
	}
}
