# The geo filter for the public edge (see main.go). Static binary, no shell, no package manager:
# the image holds the program and nothing else. The MaxMind database is NOT in it; it is read from
# the NFS share at runtime, so a new database never needs a rebuild (k8s/platform/geofence).
#
#   bin/geofence-build            build, test, push to the registry and print the digest to pin
FROM golang:1.27.5-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN go vet ./... && go test ./... \
 && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /geofence .

FROM gcr.io/distroless/static-debian13:nonroot
COPY --from=build /geofence /geofence
USER 65532:65532
ENTRYPOINT ["/geofence"]
