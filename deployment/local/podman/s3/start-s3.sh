podman network exists data-flow || podman network create data-flow

#podman run -it --rm \
#  --name s3 \
#  --net data-flow \
#  -p 9000:9000 \
#  -p 9001:9001 \
#  -e "MINIO_ROOT_USER=admin" \
#  -e "MINIO_ROOT_PASSWORD=password123" \
#  -v minio_data:/data \
#  alpine/minio:RELEASE.2025-10-15T17-29-55Z server server /data --console-address ":9001"


  podman run -it --rm \
    --name s3 \
    --net data-flow \
    -p 9000:9000 \
    -p 9001:9001 \
    -e "MINIO_ROOT_USER=admin" \
    -e "MINIO_ROOT_PASSWORD=password123" \
    -v minio_data:/data \
    alpine/minio:RELEASE.2025-10-15T17-29-55Z server /data --console-address ":9001"