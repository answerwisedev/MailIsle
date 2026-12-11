#!/bin/sh
set -eu
: "${CNB_DOCKER_REGISTRY:?Missing CNB registry}"
: "${CNB_REPO_SLUG_LOWERCASE:?Missing CNB repository}"

revision=$(git rev-parse HEAD)
short_rev=$(git rev-parse --short HEAD)
branch=${CNB_BRANCH:-main}
printf '%s' "$revision" | grep -Eq '^[a-f0-9]{40}$'

image="${CNB_DOCKER_REGISTRY}/${CNB_REPO_SLUG_LOWERCASE}"

docker pull "$image:server-latest" >/dev/null 2>&1 || true
docker build --pull \
    --cache-from "$image:server-latest" \
    --label "org.opencontainers.image.revision=$revision" \
    --label "org.opencontainers.image.source=https://cnb.cool/${CNB_REPO_SLUG_LOWERCASE}" \
    -f MailisleServer/Dockerfile.release \
    -t "$image:server-$revision" \
    -t "$image:server-latest" \
    .

docker pull "$image:web-latest" >/dev/null 2>&1 || true
docker build --pull \
    --cache-from "$image:web-latest" \
    --build-arg "SOURCE_REVISION=$short_rev" \
    --label "org.opencontainers.image.revision=$revision" \
    --label "org.opencontainers.image.source=https://cnb.cool/${CNB_REPO_SLUG_LOWERCASE}" \
    -f MailisleWeb/Dockerfile \
    -t "$image:web-$revision" \
    -t "$image:web-latest" \
    MailisleWeb

sh scripts/ci/smoke-images.sh "$image" "$revision"

docker push "$image:server-$revision"
docker push "$image:web-$revision"

head_revision=$(git ls-remote origin "refs/heads/$branch" | cut -f1)
if [ "$head_revision" != "$revision" ]; then
    echo 'A newer commit exists; retaining these images for review and rollback.'
    exit 0
fi

docker push "$image:server-latest"
docker push "$image:web-latest"
echo 'Published server-latest and web-latest images.'
