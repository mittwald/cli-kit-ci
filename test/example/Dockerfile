# The image go-container builds in the cli-kit-ci self-test; never pushed.
FROM golang:1.27-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
# The image tag, passed by go-container.
ARG VERSION=dev
RUN CGO_ENABLED=0 go build -trimpath \
      -ldflags "-s -w -X github.com/mittwald/cli-kit/buildinfo.Version=${VERSION}" \
      -o /out/example ./cmd/example \
 && /out/example version

FROM alpine:3.22
COPY --from=build /out/example /usr/local/bin/example
ENTRYPOINT ["example"]
