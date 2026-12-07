#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
# Regenerate attribution/DEPENDENCY_ATTRIBUTION: the third-party code bundled in the Docker image.
# Needs docker and jq; everything else runs in the images the Dockerfile builds with. See attribution/README.md.
set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
REPO_ROOT="$( cd "$SCRIPT_DIR/.." && pwd )"
WORK_DIR="$REPO_ROOT/.temp_attribution"
OUTPUT_FILE="$REPO_ROOT/attribution/DEPENDENCY_ATTRIBUTION"
TEMP_FILE="$WORK_DIR/attribution.json"

cleanup() {
    echo "Cleaning up..."
    rm -rf "$WORK_DIR"
}

trap cleanup EXIT
rm -rf "$WORK_DIR" && mkdir -p "$WORK_DIR"

# Node.js dependencies: the production dependency tree of the instrumentation package, installed from the lockfile in
# the Node image the Dockerfile builds with. License and texts come from each installed package's own files.
echo "Generating dependency attribution..."
TEMP_NODE="$WORK_DIR/node.json"
TEMP_RUST="$WORK_DIR/rust.json"
NODE_IMAGE=$(awk '$1 == "FROM" { print $2; exit }' "$REPO_ROOT/Dockerfile")
docker run --rm -i -v "$REPO_ROOT:/repo:ro" "$NODE_IMAGE" bash -c '
    set -euo pipefail
    mkdir /work && tar -C /repo --exclude=./.git --exclude=node_modules -cf - . | tar -C /work -xf - && cd /work
    npm ci > /dev/null
    npm ls --omit=dev --all --json -w aws-distro-opentelemetry-node-autoinstrumentation > /tmp/tree.json
    node - /tmp/tree.json' > "$TEMP_NODE" <<'EOF'
const fs = require("fs");
const path = require("path");

// Every installed package directory, by folder name (an npm alias for some) and version.
const dirs = {};
function walk(nodeModules) {
  if (!fs.existsSync(nodeModules)) return;
  for (const entry of fs.readdirSync(nodeModules)) {
    const names = entry.startsWith("@") ? fs.readdirSync(path.join(nodeModules, entry)).map((n) => `${entry}/${n}`) : [entry];
    for (const name of names) {
      const dir = path.join(nodeModules, name);
      const manifest = path.join(dir, "package.json");
      if (!fs.existsSync(manifest)) continue;
      const pkg = JSON.parse(fs.readFileSync(manifest, "utf8"));
      dirs[`${name}@${pkg.version}`] ??= dir;
      walk(path.join(dir, "node_modules"));
    }
  }
}
walk("/work/node_modules");
for (const workspace of fs.readdirSync("/work")) walk(path.join("/work", workspace, "node_modules"));

// Every package in the tree except the instrumentation package itself, by name@version.
const deps = new Map();
(function collect(node) {
  for (const [name, child] of Object.entries(node.dependencies || {})) {
    if (child.version && !child.resolved?.startsWith("file:")) deps.set(`${name}@${child.version}`, [name, child.version]);
    collect(child);
  }
})(JSON.parse(fs.readFileSync(process.argv[2], "utf8")));

function texts(dir, pattern) {
  const files = fs.readdirSync(dir).filter((f) => pattern.test(f) && fs.statSync(path.join(dir, f)).isFile()).sort();
  const read = (f) => fs.readFileSync(path.join(dir, f), "utf8").trim();
  if (files.length === 0) return "UNKNOWN";
  if (files.length === 1) return read(files[0]);
  return files.map((f) => `--- ${f} ---\n${read(f)}`).join("\n\n");
}

const out = new Map();
for (const [alias, version] of deps.values()) {
  const dir = dirs[`${alias}@${version}`];
  if (!dir) throw new Error(`${alias}@${version} is in the tree but not installed`);
  const pkg = JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8"));
  const legacy = [].concat(pkg.licenses || []).map((l) => l.type || l);
  const repository = typeof pkg.repository === "string" ? pkg.repository : pkg.repository?.url;
  out.set(`${pkg.name}@${version}`, {
    Author: (typeof pkg.author === "string" ? pkg.author : pkg.author?.name) || "UNKNOWN",
    License: (typeof pkg.license === "string" ? pkg.license : pkg.license?.type) || legacy.join(" OR ") || "UNKNOWN",
    LicenseText: texts(dir, /^(LICEN[CS]E|COPYING|COPYRIGHT)/i),
    Name: pkg.name,
    NoticeText: texts(dir, /^NOTICE/i),
    URL: pkg.homepage || repository || "UNKNOWN",
    Version: version,
  });
}
console.log(JSON.stringify([...out.values()], null, 1));
EOF

# Generate Rust attribution for cp-utility (/bin/cp in the image), in the Rust image the Dockerfile builds it with.
echo "Generating Rust dependency attribution for cp-utility..."
RUST_IMAGE=$(awk '$1 == "FROM" && $3 == "AS" && $4 == "builder" { print $2 }' "$REPO_ROOT/Dockerfile")
docker run --rm -v "$REPO_ROOT:/repo:ro" "$RUST_IMAGE" \
    /repo/scripts/attribution/rust_attribution.sh /repo/tools/cp-utility > "$TEMP_RUST"

# Combine Node.js and Rust dependencies
jq -s 'add | sort_by(.Name)' "$TEMP_NODE" "$TEMP_RUST" > "$TEMP_FILE"

if [ -f "$OUTPUT_FILE" ]; then
    echo "Merging with existing attribution..."
    # Merge: Index by Name@Version, preserve License/NoticeText/LicenseText from old file when new value is UNKNOWN,
    # allowing manual replacement if pip-license cannot find data.
    # Version changes trigger full refresh. Removes stale entries.
    jq -s -f "$SCRIPT_DIR/attribution/merge.jq" "$OUTPUT_FILE" "$TEMP_FILE" > "${TEMP_FILE}.merged"
    mv "${TEMP_FILE}.merged" "$TEMP_FILE"
fi

echo "Applying Apache-2.0 license text where applicable..."
# Sometimes pip-license struggles to find license text specifically for Apache-2.0/Apache Software License, give it
# a hand when this happens.
# The repository's own LICENSE is the Apache-2.0 text, so no download is needed.
jq --sort-keys --rawfile apacheLicense "$REPO_ROOT/LICENSE" '
    map(
        if ((.License == "Apache-2.0" or .License == "Apache Software License") and (.LicenseText == "UNKNOWN" or .LicenseText == null or .LicenseText == "")) then
            .LicenseText = $apacheLicense
        else
            .
        end
    )
' "$TEMP_FILE" > "${TEMP_FILE}.final"
mv "${TEMP_FILE}.final" "$OUTPUT_FILE"

# A package that ships no license file: point to the package instead.
jq --sort-keys 'map(if .LicenseText == "UNKNOWN" then .LicenseText = .URL else . end)' "$OUTPUT_FILE" > "$TEMP_FILE"
mv "$TEMP_FILE" "$OUTPUT_FILE"

echo "Dependency attribution generated at: $OUTPUT_FILE ($(jq length "$OUTPUT_FILE") entries)"
