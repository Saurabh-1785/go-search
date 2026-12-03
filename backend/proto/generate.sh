#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
python -m grpc_tools.protoc -Iproto --go_out=go-backend --go_opt=module=search-engine \
  --go-grpc_out=go-backend --go-grpc_opt=module=search-engine \
  --python_out=python-backend --grpc_python_out=python-backend proto/search.proto
