#!/usr/bin/env bash
# Adds new Trilon blog posts and new @nestjs npm packages to the lists in
# .github/nestjs-watch/ and sets found=true in $GITHUB_OUTPUT when there are any.
set -euo pipefail
export LC_ALL=C

dir=.github/nestjs-watch
posts_file=$dir/trilon-posts.txt
packages_file=$dir/nestjs-packages.txt

posts=$(curl -fsSL https://trilon.io/blog | { grep -oE 'href="/blog/[a-z0-9-]+"' || true; } \
  | sed -E 's|href="/blog/([^"]+)"|https://trilon.io/blog/\1|' | sort -u)
packages=$(curl -fsSL https://registry.npmjs.org/-/org/nestjs/package | jq -r 'keys[]' | sort -u)

if [ -z "$posts" ]; then
  echo "::error::No posts parsed from trilon.io/blog: the page layout changed, fix the grep"
  exit 1
fi
if [ -z "$packages" ]; then
  echo "::error::No packages returned for the @nestjs npm org"
  exit 1
fi

touch "$posts_file" "$packages_file"
new_posts=$(comm -13 "$posts_file" <(echo "$posts"))
new_packages=$(comm -13 "$packages_file" <(echo "$packages"))

# Union, so posts that paginate off the first page are not reported again later.
sort -u "$posts_file" <(echo "$posts") -o "$posts_file"
sort -u "$packages_file" <(echo "$packages") -o "$packages_file"

found=false
if [ -n "$new_posts$new_packages" ]; then
  found=true
fi

{
  echo "### New Trilon posts"
  echo "${new_posts:-none}"
  echo "### New @nestjs packages"
  echo "${new_packages:-none}"
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"

echo "found=$found" >> "${GITHUB_OUTPUT:-/dev/null}"
