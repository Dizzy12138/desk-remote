#!/bin/bash
# get.sh <artifact of this run> <folder> <seconds>
end=$((SECONDS+$3))
while ((SECONDS<end)); do
  id=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/artifacts?name=$1" --jq '.artifacts[0].id//empty')
  if [[ -n $id ]]; then mkdir -p "$2"; gh api "repos/$GITHUB_REPOSITORY/actions/artifacts/$id/zip" > "$2/a.zip" && unzip -qo "$2/a.zip" -d "$2" && exit 0; fi
  sleep 1
done
echo "no $1"; exit 1
