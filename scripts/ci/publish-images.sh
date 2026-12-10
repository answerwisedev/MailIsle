#!/bin/sh
set -eu
: "${CNB_DOCKER_REGISTRY:?Missing CNB registry}"
: "${CNB_REPO_SLUG_LOWERCASE:?Missing CNB repository}"
revision=$(git rev-parse HEAD)
branch=${CNB_BRANCH:-main}
printf '%s' "$revision" | grep -Eq '^[a-f0-9]{40}$'
base="${CNB_DOCKER_REGISTRY}/${CNB_REPO_SLUG_LOWERCASE}"
for component in server web; do
    case "$component" in
      server) dockerfile=MailServer/Dockerfile.release ;;
      web) dockerfile=MailApp/Dockerfile.release ;;
    esac
    image="$base/$component"
    docker build --pull --label "org.opencontainers.image.revision=$revision" \
        --label "org.opencontainers.image.source=https://cnb.cool/${CNB_REPO_SLUG_LOWERCASE}" \
        -f "$dockerfile" -t "$image:$revision" .
done
sh scripts/ci/smoke-images.sh "$base" "$revision"
for component in server web; do
    docker push "$base/$component:$revision"
done
head_revision=$(git ls-remote origin "refs/heads/$branch" | cut -f1)
if [ "$head_revision" != "$revision" ]; then
    echo 'A newer commit exists; retaining these images for review and rollback.'
    exit 0
fi
for component in server web; do
    image="$base/$component"
    docker tag "$image:$revision" "$image:latest"
    docker push "$image:latest"
done
echo 'Images published. Coolify placement is configured separately; no deployment was triggered.'
