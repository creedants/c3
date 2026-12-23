# C3 Blood experiment

This branch builds the Mac host and iPhone client with an optional Blood static library. The default build stays Swift. This is a partial port toward a whole-app rewrite. The UI, application lifecycle, capture and playback APIs, network stack, authentication, WebRTC, accessibility, and agent integration still run in their existing implementations. No protocol or storage migration is required.

Use [Blood 0.0.21](https://github.com/anomalyco/blood/releases/tag/v0.0.21), Clang and Swift 6.2 or newer. From the repository root:

```sh
Blood/build.sh
tools/check-controls.sh
tools/check-controls.sh blood
Blood/bench.sh
```

The first command generates a static archive, C header and module map under `.build/blood/native`. On Apple Silicon with Xcode, use `Blood/build.sh macos-arm64` and `Blood/build.sh ios-arm64` for separate unsigned builds. Neither command deploys or replaces an installed app.

## Linux x86-64 measurements

Ryzen 7 7735HS, Swift 6.2.4 with `-O`, Blood 0.0.21 release. Times are nanoseconds per operation, expressed as the median and 95th percentile of 21 batch averages after a discarded warmup. The binaries run sequentially, Swift first. Low single-digit numbers are sensitive to optimizer and timer effects.

| Operation | Swift median / p95 | Blood median / p95 |
| --- | ---: | ---: |
| Trail geometry including input copy | 600 / 609 | 348 / 353 |
| Match against bundled lexicon | 587322 / 654960 | 403383 / 521829 |
| Viewport offset | 2 / 2 | 14 / 18 |
| Encode 960 mono samples | 49875 / 50360 | 1410 / 1437 |
| Swift preallocated control in each binary | 1388 / 1411 | 1394 / 1424 |

The matcher uses the first 240 ranked words traced through synthetic key centers. Swift still selects candidates and scores matches. Blood resamples their paths. The trail uses 60–127 generated touches. The viewport test mixes tracking and centering. The audio baseline models the original per-sample Data append in an isolated packet, while both buffered implementations allocate once. The buffered Swift control explains the apparent 35× gain. The isolated viewport calculation regressed across the ABI.

The runner compares aggregate output checksums and separately verifies decoding and energy over all PCM16 values, then compares encoded bytes including nonfinite and out-of-range inputs. This does not measure user gesture accuracy, frame rate, network latency, battery use, or end-to-end interaction time. Keep the experiment unmerged.
