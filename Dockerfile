# Static binary in a distroless image: no shell, no package manager, runs as uid 65532.
FROM golang:1.27@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS build
WORKDIR /src
COPY go.mod ./
COPY app/ app/
RUN CGO_ENABLED=0 go build -trimpath -ldflags=-s -o /out/app ./app

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
ARG VERSION=dev
ENV VERSION=$VERSION
COPY --from=build /out/app /app
EXPOSE 8080
ENTRYPOINT ["/app"]
