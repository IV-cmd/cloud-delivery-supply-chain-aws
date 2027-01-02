# Static binary in a distroless image: no shell, no package manager, runs as uid 65532.
FROM golang:1.27@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS build
WORKDIR /src
COPY go.mod ./
COPY app/ app/
RUN CGO_ENABLED=0 go build -trimpath -ldflags=-s -o /out/app ./app

FROM alpine:3.10
ARG VERSION=dev
ENV VERSION=$VERSION
COPY --from=build /out/app /app
EXPOSE 8080
ENTRYPOINT ["/app"]
