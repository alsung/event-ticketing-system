# The migration runner for Kubernetes: the same migrate/migrate image that
# docker compose uses, with the migrations baked in. Baking them in means the
# image tag pins the schema version, and the cluster needs no volume or
# ConfigMap to carry SQL files.
FROM migrate/migrate:v4.17.1
COPY migrations /migrations
ENTRYPOINT ["migrate", "-path", "/migrations"]
CMD ["up"]
