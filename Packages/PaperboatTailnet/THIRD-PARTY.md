# Third-party software in PaperboatTailnet

What an app that links this package carries from other people, and under which
licenses. The iOS app is closed source and paid, so the rule is: MIT, BSD,
Apache-2.0, ISC or zlib; MPL-2.0 only as unmodified files; nothing under the
GPL, LGPL or AGPL.

**State on 2026-12-18: everything compiled in is BSD-3-Clause, BSD-2-Clause,
MIT or Apache-2.0. Nothing is under the MPL, and nothing under the GPL, LGPL or
AGPL.**

## What is compiled in

One binary: `TailscaleKit.framework`, built by `Scripts/build-frameworks.sh`
from [github.com/tailscale/libtailscale](https://github.com/tailscale/libtailscale)
at commit `6e39932dde8ba75d13a79281cb0792d78e74e79f` (2026-12-08), taken as it
is, with no file changed. It has two parts:

- TailscaleKit's Swift sources (`swift/TailscaleKit` in that repository),
  BSD-3-Clause, with no package of their own.
- A static Go library, `libtailscale`, which is Tailscale's `tsnet` and what it
  imports: the modules below, at the versions libtailscale's `go.mod` and
  `go.sum` fix, compiled with Go 1.27.4.

The package's own Swift sources (`Sources/PaperboatTailnet`) are ours and use
nothing else.

| Module | Version | License | License files | Packages | Files |
| --- | --- | --- | --- | ---: | ---: |
| tailscale.com | v1.106.3 | BSD-3-Clause | LICENSE | 200 | 644 |
| github.com/tailscale/libtailscale | commit 6e39932dde8b | BSD-3-Clause | LICENSE | 1 | 8 |
| Go standard library and runtime | go1.27.4 | BSD-3-Clause | LICENSE, src/vendor/golang.org/x/crypto/LICENSE, src/vendor/golang.org/x/net/LICENSE, src/vendor/golang.org/x/text/LICENSE | 218 | 1289 |
| filippo.io/edwards25519 | v1.2.0 | BSD-3-Clause | LICENSE | 2 | 11 |
| github.com/fxamacker/cbor/v2 | v2.9.3 | MIT | LICENSE | 1 | 15 |
| github.com/gaissmai/bart | v0.29.0 | MIT | LICENSE | 8 | 20 |
| github.com/go-json-experiment/json | v0.0.0-20260820222146-c27c302e5fc3 | BSD-3-Clause | LICENSE | 3 | 5 |
| github.com/golang/groupcache | v0.0.0-20241129210726-2c02b8208cf8 | Apache-2.0 | LICENSE | 1 | 1 |
| github.com/google/btree | v1.1.3 | Apache-2.0 | LICENSE | 1 | 1 |
| github.com/hdevalence/ed25519consensus | v0.2.0 | BSD-3-Clause | LICENSE | 1 | 2 |
| github.com/huin/goupnp | v1.3.0 | BSD-2-Clause | LICENSE | 6 | 14 |
| github.com/klauspost/compress | v1.20.2 | Apache-2.0, BSD-3-Clause, MIT | LICENSE, internal/snapref/LICENSE, zstd/internal/xxhash/LICENSE.txt | 7 | 65 |
| github.com/pires/go-proxyproto | v0.15.0 | Apache-2.0 | LICENSE | 1 | 9 |
| github.com/tailscale/peercred | v0.0.0-20250107143737-35a0c7bd7edc | BSD-3-Clause | LICENSE | 1 | 2 |
| github.com/tailscale/wireguard-go | v0.0.0-20261121000637-a8c4fbf26d6c | MIT | LICENSE | 8 | 48 |
| github.com/x448/float16 | v0.8.4 | MIT | LICENSE | 1 | 1 |
| go4.org/mem | v0.0.0-20240501181205-ae6ca9944745 | Apache-2.0 | LICENSE | 1 | 3 |
| go4.org/netipx | v0.0.0-20260823151212-3075585bcbeb | BSD-3-Clause | LICENSE | 1 | 4 |
| golang.org/x/crypto | v0.59.0 | BSD-3-Clause | LICENSE | 13 | 36 |
| golang.org/x/exp | v0.0.0-20260908205506-85c1c2202aba | BSD-3-Clause | LICENSE | 2 | 2 |
| golang.org/x/net | v0.62.0 | BSD-3-Clause | LICENSE | 11 | 115 |
| golang.org/x/oauth2 | v0.37.0 | BSD-3-Clause | LICENSE | 3 | 10 |
| golang.org/x/sync | v0.25.0 | BSD-3-Clause | LICENSE | 1 | 1 |
| golang.org/x/sys | v0.50.0 | BSD-3-Clause | LICENSE | 2 | 45 |
| golang.org/x/term | v0.48.0 | BSD-3-Clause | LICENSE | 1 | 4 |
| golang.org/x/text | v0.44.0 | BSD-3-Clause | LICENSE | 4 | 17 |
| golang.org/x/time | v0.16.0 | BSD-3-Clause | LICENSE | 1 | 2 |
| gvisor.dev/gvisor | v0.0.0-20261117040555-0303b2605d5e | Apache-2.0, BSD-3-Clause, MIT | LICENSE | 41 | 320 |

The Mac's library has the same modules at the same versions and four more:
github.com/coder/websocket v1.8.15 (ISC), github.com/mitchellh/go-ps v1.0.0
(MIT), github.com/tailscale/certstore v0.1.1-0.20260409135935-3638fb84b77d (MIT)
and github.com/tailscale/hujson v0.0.0-20260727124030-b80ff77dac4f
(BSD-3-Clause); `Scripts/third-party.sh --macos` prints its table and writes the
license texts Paperboat Host carries, `Support/Tailscale-Notices.txt`.

"Packages" and "Files" count what the iOS build compiles from the module: 541
Go packages and 2694 source files in all.

Two rows name more than one license:

- **github.com/klauspost/compress**: its `LICENSE` is BSD-3-Clause for the
  module and lists the parts that differ. Of those the build links
  `internal/snapref` (BSD-3-Clause) and `zstd/internal/xxhash` (MIT). The
  Apache-2.0 part (`gzhttp`) and the other MIT parts (`s2/cmd/...`) are not
  linked.
- **gvisor.dev/gvisor**: Apache-2.0, and its `LICENSE` adds that some files
  carry MIT or a three-clause BSD license in their header.

## How this was established

`Scripts/third-party.sh` makes the table. `Scripts/build-frameworks.sh` writes
down, with `go list -deps` under the same platform and build tags as the iOS
library, every Go package that goes into it with its module and the files that
are compiled (`build/go-packages-ios.tsv`). For each package the script takes
the license files in its folder and in every folder above it up to the module's
root, and names each by its text, not by its file name. It then reads all 2694
compiled files for

- a license of another kind named anywhere in them (the GPL family, MPL, EPL,
  CDDL, SSPL, Creative Commons): none;
- SPDX tags: 640 files say BSD-3-Clause, 62 say MIT, none says anything else;
- object files somebody else built (`.syso`): none.

It stops with an error when anything falls outside the rule, so it can be run
after every change of the pinned commit:

    Scripts/build-frameworks.sh
    Scripts/third-party.sh --check

Checked by hand on top of that:

- The license texts of the modules with more than one license, and of every
  module that is not from Tailscale or the Go project.
- Data files embedded with `go:embed`: only Tailscale's own (its version files
  and the list of its servers to fall back on when DNS fails).
- No C++ and no Objective-C. The C and assembly files all belong to the
  modules above and are covered by their licenses: Go's own runtime,
  libtailscale's `tailscale.c`, and assembly in golang.org/x,
  klauspost/compress and gVisor.
- The Apache-2.0 modules have no `NOTICE` file.
- The table agrees with Tailscale's own list for its Apple apps
  (`licenses/apple.md` in tailscale.com v1.106.3) for every module in both.
  `golang.org/x/oauth2` is not in that list; its `LICENSE` is the Go project's
  BSD-3-Clause.
- Go keeps BoringSSL's license (which contains the OpenSSL license) in
  `src/crypto/internal/boring`. It covers an object file for Linux that is
  linked only when Go is built with `GOEXPERIMENT=boringcrypto`. It is not
  linked here, so the script leaves that text out.

Limits of this check: it reads license files and what source files say about
themselves. It does not compare code against other projects, and it is not
legal advice.

## What these licenses ask of the app

- Reproduce the copyright notices and license texts with the app, for example
  on an acknowledgements screen or page. `Scripts/third-party.sh` writes them
  all, 46 files, into `build/THIRD-PARTY-NOTICES.txt` for that.
- Do not use the names of Tailscale, Google or the other authors to endorse or
  promote the app (the third clause of the BSD licenses). "Tailscale" and
  "WireGuard" are trademarks of their owners; the licenses give no right to
  them beyond saying what the app works with.
- Nothing asks for the app's source code.

The `PATENTS` files of Tailscale and of the Go project give additional rights
and ask for nothing.

## What is left out of the build

Parts of Tailscale are compiled out with its own build tags; the sources stay
as they are:

- `ts_omit_logtail`, `ts_omit_netlog`: uploading the node's logs and network
  flow logs to Tailscale's log server (`log.tailscale.com`). With them out no
  function that uploads is left in the binary.
- `ts_omit_webclient`: the node's built-in web interface with its ready-made
  JavaScript.
- `ts_omit_captiveportal`: asking `controlplane.tailscale.com` and
  `login.tailscale.com` over plain HTTP whether a Wi-Fi sign-in page is in the
  way.
- `ts_omit_debugportmapper`: a debugging aid.
- In the simulator's and the Mac's libraries only, `ts_omit_portmapper`: asking
  the router to open a port (NAT-PMP, PCP, UPnP), so that tests and trial runs
  on a developer's Mac leave its network alone. The library for a real iPhone
  or iPad keeps it, and so links `github.com/huin/goupnp`.

## Not compiled into the app

- The macOS slice of the framework exists only so that `swift test` can run on
  a Mac. It is built from the same sources.
- The test tailnet under `Tests/servers/tailnet`: headscale 0.29.8
  (BSD-3-Clause, downloaded as a program and run locally), and Tailscale's
  `derper` and the stand-in Mac `peer`, both built from tailscale.com v1.106.3
  (BSD-3-Clause). They run on the developer's Mac and are in no product.

## When libtailscale changes

Change `LIBTAILSCALE_COMMIT` in `Scripts/build-frameworks.sh`, run it, run
`Scripts/third-party.sh`, and bring the commit, the table and the counts in
this file up to date with what it prints. Read every line it lists under
"To look at" before going on.
