#!/bin/bash
# What is compiled into TailscaleKit, and under which licenses: reads the list
# of Go packages and files the last Scripts/build-frameworks.sh run linked for
# iOS (build/go-packages-ios.tsv) or, with --macos, for the Mac, finds the license files that cover each
# package in Go's module folders, and names the license of every file by its
# text.
#
#   Scripts/third-party.sh            the table of THIRD-PARTY.md, on standard output
#   Scripts/third-party.sh --check    only the verdict
#   Scripts/third-party.sh --macos [--check]    the same for the Mac's library
#
# Either way it fails when anything is outside the rule (the app is closed
# source and paid): MIT, BSD, Apache-2.0, ISC and zlib are fine; MPL-2.0 only
# as unmodified files, so it is pointed out; anything else is pointed out for a
# person to read. So is every compiled file that names a license of the GPL
# family or carries an SPDX tag outside the rule, whatever its module's license
# file says, and every object file somebody else built.
#
# It also writes build/THIRD-PARTY-NOTICES.txt: every one of those license
# texts, one after another, which is what these licenses ask an app to carry;
# with --macos, Support/Tailscale-Notices.txt of the repository, which
# Scripts/build.sh puts into Paperboat Host.
#
# After moving to another libtailscale: run it and bring THIRD-PARTY.md up to
# date with what it prints.
set -euo pipefail
PACKAGE="$(cd "$(dirname "$0")/.." && pwd)"
PLATFORM=ios
NOTICES="$PACKAGE/build/THIRD-PARTY-NOTICES.txt"
if [ "${1:-}" = --macos ]; then
    PLATFORM=macos
    NOTICES="$PACKAGE/../../Support/Tailscale-Notices.txt"
    shift
fi
PACKAGES="$PACKAGE/build/go-packages-$PLATFORM.tsv"
[ -s "$PACKAGES" ] || { echo "error: no $PACKAGES; run Scripts/build-frameworks.sh first" >&2; exit 1; }

exec python3 -I - "$PACKAGES" "$NOTICES" "${1:-}" <<'EOF'
import os, re, sys

packages, notices, mode = sys.argv[1:4]
STANDARD = 'Go standard library and runtime'
LICENSE_NAME = re.compile(r'^(licen[sc]e|copying|unlicense)([.-].*)?$', re.I)
NOTICE_NAME = re.compile(r'^(notice|patents)([.-].*)?$', re.I)
ALLOWED = {'MIT', 'BSD-2-Clause', 'BSD-3-Clause', 'Apache-2.0', 'ISC', 'Zlib'}
# A license of another kind named in a source file. The short names only where
# they read as a license (GPL, LGPL-2.1, MPL 2.0), not as a word of the code.
OTHER = re.compile(r'GNU (Lesser |Library |Affero )?General Public|\b[AL]?GPL(v\d|-\d)?\b|Mozilla Public License|'
                   r'\bMPL[- ]?v?[12]\b|Eclipse Public|\bEPL[- ]?v?[12]\b|Common Development and Distribution|\bCDDL\b|'
                   r'Server Side Public|Creative Commons|\bCC[- ]BY\b')
TAG = re.compile(r'SPDX-License-Identifier:\s*([^*\n]+)')

def kinds(text):
    """The licenses a file's text is, by the sentences only they have."""
    flat = ' '.join(text.split())
    found = set()
    if 'Apache License' in flat and 'Version 2.0' in flat:
        found.add('Apache-2.0')
    if 'Redistribution and use in source and binary forms' in flat:
        if 'All advertising materials mentioning features' in flat:
            found.add('BSD-4-Clause')
        found.add('BSD-3-Clause' if re.search(r'Neither the name|may not be used to endorse', flat) else 'BSD-2-Clause')
    if 'Permission is hereby granted, free of charge' in flat:
        found.add('MIT')
    if re.search(r'Permission to use, copy, modify, and(/or)? distribute this software for any purpose', flat):
        found.add('ISC')
    if "This software is provided 'as-is', without any express or implied warranty" in flat:
        found.add('Zlib')
    if 'Mozilla Public License' in flat:
        found.add('MPL-2.0')
    if re.search(r'GNU AFFERO GENERAL PUBLIC', flat, re.I):
        found.add('AGPL')
    elif re.search(r'GNU LESSER GENERAL PUBLIC|GNU LIBRARY GENERAL PUBLIC', flat, re.I):
        found.add('LGPL')
    elif re.search(r'GNU GENERAL PUBLIC LICENSE', flat, re.I):
        found.add('GPL')
    if 'free and unencumbered software released into the public domain' in flat:
        found.add('Unlicense')
    if 'CC0 1.0 Universal' in flat:
        found.add('CC0-1.0')
    return found

modules = {}    # name -> version, root, license and notice files (relative path -> text), packages, files
problems = []
tags = {}       # SPDX tag -> number of compiled files that carry it
objects = False # whether any ready-made object file is linked
for line in open(packages):
    fields = line.rstrip('\n').split('\t')
    if len(fields) != 6:
        sys.exit(f'error: {packages} is from an older build script; run Scripts/build-frameworks.sh --force')
    directory, name, version, root, files = fields[1], fields[2], fields[3], fields[4], fields[5].split()
    if not name:
        # A package of Go itself: its folder is <Go's folder>/src/...
        root = directory[:directory.index('/src/')]
        name, version = STANDARD, re.sub(r'^.*-(go[\d.]+)\..*$', r'\1', os.path.basename(root))
    module = modules.setdefault(name, {'version': version, 'root': root, 'texts': {}, 'packages': 0, 'files': 0})
    module['packages'] += 1
    module['files'] += len(files)
    # The license files that cover this package: its own folder's, and every folder's above it.
    folder = directory
    while True:
        for entry in sorted(os.listdir(folder)):
            file = os.path.join(folder, entry)
            if os.path.isfile(file) and (LICENSE_NAME.match(entry) or NOTICE_NAME.match(entry)):
                module['texts'][os.path.relpath(file, root)] = open(file, errors='replace').read()
        if os.path.realpath(folder) == os.path.realpath(root) or len(folder) <= len(root):
            break
        folder = os.path.dirname(folder)
    for entry in files:
        relative = os.path.relpath(os.path.join(directory, entry), root)
        if entry.endswith('.syso'):
            objects = True
            problems.append(f'{name}: {relative} is an object file somebody else built; find out from what')
            continue
        for number, text in enumerate(open(os.path.join(directory, entry), errors='replace'), 1):
            tag = TAG.search(text)
            if tag:
                tag = tag.group(1).strip()
                tags[tag] = tags.get(tag, 0) + 1
                if tag not in ALLOWED:
                    problems.append(f'{name}: {relative}:{number} is tagged {tag}')
            elif OTHER.search(text):
                problems.append(f'{name}: {relative}:{number} names another license: {text.strip()[:120]}')

# Go keeps the license of BoringSSL beside the package that can link it: an
# object file for Linux, used only when Go is built with GOEXPERIMENT=boringcrypto.
# With no object file linked it covers nothing here.
if not objects:
    modules.get(STANDARD, {'texts': {}})['texts'].pop('src/crypto/internal/boring/LICENSE', None)

rows, texts = [], []
first = ['tailscale.com', 'github.com/tailscale/libtailscale', STANDARD]
for name in sorted(modules, key=lambda n: (first.index(n) if n in first else len(first), n.lower())):
    module = modules[name]
    found, listed = set(), []
    for relative, text in sorted(module['texts'].items()):
        if LICENSE_NAME.match(os.path.basename(relative)):
            kind = kinds(text)
            found |= kind
            listed.append(relative)
            if not kind:
                problems.append(f'{name}: {relative} is not a license this script knows; read it')
        texts.append((name, module['version'], relative, text))
    if not listed:
        problems.append(f'{name}: no license file found')
    for kind in sorted(found - ALLOWED):
        problems.append(f'{name}: {kind}' + (' (allowed only as unmodified files)' if kind == 'MPL-2.0' else ' is outside the rule'))
    # libtailscale has no version: its folder is named after the commit.
    rows.append((name, module['version'] or 'commit ' + os.path.basename(module['root']).rsplit('-', 1)[-1], ', '.join(sorted(found)) or '?', ', '.join(listed),
                 module['packages'], module['files']))

with open(notices, 'w') as out:
    out.write('Paperboat includes TailscaleKit (github.com/tailscale/libtailscale), which is built from the\n'
              'following software. Each part is used under its own license, reproduced below.\n')
    for name, version, relative, text in texts:
        out.write(f'\n\n{"=" * 78}\n{name} {version}\n{relative}\n{"=" * 78}\n\n{text.rstrip()}\n')

if mode != '--check':
    print('| Module | Version | License | License files | Packages | Files |')
    print('| --- | --- | --- | --- | ---: | ---: |')
    for row in rows:
        print('| ' + ' | '.join(str(cell) for cell in row) + ' |')
    print()
    print('SPDX tags in the compiled files: ' + ', '.join(f'{tag} in {count}' for tag, count in sorted(tags.items())))
    print()
print(f'{len(rows)} modules, {sum(row[4] for row in rows)} Go packages, {sum(row[5] for row in rows)} compiled files, '
      f'{len(texts)} license and notice files -> {notices}', file=sys.stderr)
if problems:
    print('To look at:', file=sys.stderr)
    for problem in problems:
        print('  ' + problem, file=sys.stderr)
    sys.exit(1)
print('Nothing outside MIT, BSD, Apache-2.0, ISC and zlib.', file=sys.stderr)
EOF
