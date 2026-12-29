# LumaCast architecture and verification results

LumaCast serves the selected video file from the Mac and sends its URL to the TV over UPnP/DLNA. The TV reads the data and decodes the video. During direct streaming, the Mac serves requests for the file. Changing the audio track, turning subtitles on or off, or preparing a format compatible with the TV may require a temporary copy.

## Library and playback safeguards in build 35

The application acquires the single-writer lock before forwarding Finder events. The owner reads the manifest, checkpoint and linked bookmarks in the background. The window shows loading progress while Finder requests wait. Large Finder lookups use immutable queue snapshots and reject obsolete results. A mixed Finder event starts file imports in the original queue before selecting linked directories. File monitors check size, modification time and the filesystem write generation. A rename, permission change or hard link preserves playback and track choices. On volumes without a write generation, a change to ctime alone triggers a metadata refresh. Such volumes cannot reliably identify a rewrite with restored timestamps, so the app retains the active stream and choices until a confirmed content change. Linked arrivals use a file identity index, reject ambiguous candidates and check the previous location before requesting a refresh.

Both manifests are checked for a newer schema before repair or writes. The serial writer orders snapshots, checkpoint updates and backup cleanup. Explicit folder removal also purges its saved links, settings and dependent history from the backup. When every input row fails repair, the app holds both copies for a recovery decision. While previewing a backup, commands and settings that edit the library are disabled. Monitoring and deferred Finder events resume only after the recovery save succeeds. The quit delegate waits for the latest save acknowledgement before releasing the lock or stopping playback.

Playback checks the receiver UDN and control endpoint before mutations, including fallback loads and delayed commands. Stream ownership still depends on the exact published URI. An unchanged playing clock and no completed HTTP body writes for 20 seconds trigger the restart option. Each external subtitle choice refreshes the grant and file revision. Prepared video reuse checks the source, sidecar and output revisions off the main actor. Folder track scans cache successful options by file revision, intersect normalized track identities and reject stale results.

Media preparation estimates output bytes from the source, seek fraction or target bitrate plus overhead. It checks a 256 MiB reserve before launching and throughout encoding. An inactivity timer observes increasing frame counts, media time, output size and bytes read for stream verification. After 60 seconds without progress the user may wait another interval or cancel through the existing child lifetime pipe.

Xcode writes source and media diagnostics to `Contents/Resources/LumaCastBuild.plist` before signing. The Release script checks the finished signature and launches both embedded tools through LumaMediaRunner. See the README for payload precedence and explicit cache refresh.

## Playback settings

The library stores global playback preferences and separate settings for each folder. When loading data from an older version, the value of `autoNext` restores the choice to play the next episode immediately or stop. A subtitle track explicitly selected for an episode takes priority over the folder and application languages. When subtitles are enabled, LumaCast matches the language to the tracks in that file.

When resuming with a rewind, LumaCast stores the saved position and the time requested from the TV separately until it confirms the seek. Before autoplay loads the next file, LumaCast checks the current episode, folder, and TV state. The countdown uses a single cancellable wait.

## Resuming a series in version 1.5

The library snapshot records expanded branches, the column visibility setting, and the selected episode in each folder. Row selection and playback are saved independently. Each folder stores the ID of the last watched episode and its absolute playback position. Selecting another row or folder preserves that position. Playing another episode updates the history after confirmation from the TV. At the end of an episode, the resume prompt advances to the next file in that folder and disappears after the last episode.

To recover after an unexpected exit, LumaCast uses the interim position record when the queue version, episode, and folder match. A normal exit saves all changes immediately. The older version had no playback date per episode. When upgrading to 1.5, LumaCast uses a valid interim record from the older version. For other folders, it looks for the selected episode with a positive playback position, followed by the last episode in folder order with a saved position. The next playback establishes the folder's exact watch history.

The regression test used two series with 100 episodes each. In the first series, playback stopped at 05:23 in episode 20, and episode 70 was then selected. The test covered recovery after launching with a different folder open, independent resume for the second series, moving and renaming an episode, disconnecting a drive, and declining to switch a TV that was already playing. In a separate native-window test, the user opened another series while choosing a TV. The receiver still received the commands to open and seek within the original episode.

When streaming starts, the server accepts the TV's initial request with the header `TimeSeekRange.dlna.org: npt=0-`. If the receiver is still opening the file, the player waits a limited time for readiness before retrying an eligible command. When the application relaunches, it verifies the address of a manually connected TV against its UPnP identifier. For unindexed MPEG-TS transport streams, LumaCast checks the preceding keyframe and accounts for the timeline offset. If the TV rejects an MP4 remux of legacy SDR MPEG-4 Part 2 tracks from an AVI tagged XVID, DX50, or DIVX, a compatible H.264/AAC copy is available. Tests on a 640 × 480 AVI clip with stereo MP3 passed for remuxing, locating the source keyframe, and preparing a copy at the original resolution.

## Component boundaries

In version 1.3, the interface, playback control, and media processing occupied 1,039, 1,732, and 840 lines across three files, respectively. Version 1.4 split the source by component responsibility. Xcode picks up new Swift files from the source tree automatically.

| Folder in `Sources/TVStream` | Responsibility |
| --- | --- |
| `App` | Window and application lifecycle, menu and keyboard commands, and opening files from Finder. |
| `Views` | Series navigation, episode lists, settings for the selected file, TV selection, and playback controls. The native AppKit table handles selection, drag and drop, and row commands. |
| `Library` | Folders, episode ordering, file identity, importing, file access, reading legacy queues, and saving positions. `Monitoring` detects changes on disk. A separate step reconciles the folder snapshot with the library entries. |
| `Playback` | Current session state. Separate components prepare the stream, send commands in order, verify the position, and restore the connection. The folder selected in the interface and the movie playing on the TV have independent state. |
| `Networking/UPnP` and `Networking/HTTP` | TV discovery, description parsing, and command responses. The HTTP server serves the selected video, supports byte ranges, and closes connections when the published stream is withdrawn. |
| `Media` | Stream metadata, caching, audio and subtitle selection, remuxing, HDR verification, seeking, and child process management. |

## Resource use

- **Opening the library.** LumaCast restores folders, selected episodes, and positions. Visible rows read durations from file headers. The details pane and player request full track and HDR metadata. LumaCast defers reading nearby files while preparing or buffering video. Minimizing the window also pauses these requests.
- **Metadata cache.** Up to 32 recent headers stay in memory within a 2 MiB limit. Duration and track scans also save the header alongside the duration when both fit in one 64 KiB disk entry. A full probe reuses this header, samples frames when needed for HDR and color checks, then replaces the entry with the result. Older duration-only entries remain readable. File identity, size, timestamps and extension determine whether an entry is current. The disk cache is periodically pruned to 256 entries.
- **Queue and progress.** When a row moves, the next lookup that encounters an outdated index rebuilds the folder's row positions in one pass. Each metadata update can then change one row in place while preserving existing snapshots. The serial writer saves interim playback positions only for the last successfully saved library revision. A failed library save leaves the previous position recoverable.
- **Watching for new episodes.** A linked local folder uses one recursive FSEvents subscription. A regular notification refreshes the affected directories. If events are dropped, LumaCast reconciles the entire tree. When FSEvents notifications are unavailable, fallback monitoring shares a budget of 96 file descriptors, runs periodic reconciliations, and retries disconnected drives less often. An incomplete snapshot of an unavailable folder preserves the previous episode list. A single shared subscription tracks changes in the parent directories of manually added files.
- **Watched status.** An episode's watched status belongs to its folder. Confirmed deletion removes the row and clears the saved position and recovery records. LumaCast can preserve the watched status when the file moves between linked folders. It retains the information needed to detect a move for up to five minutes after the change.
- **TV discovery.** If a receiver is saved, LumaCast makes one attempt to find it at launch. Opening the TV picker starts discovery and retries while the list is visible. Closing the list cancels the discovery it started.
- **Playback and pause.** After three consecutive confirmations that the TV's clock is progressing normally, the polling interval increases from one second to three. LumaCast returns to frequent polling if the position jumps, the clock stops, or the movie reaches its final eight seconds. If the duration is unknown, the polling interval stays at one second during playback. While paused, LumaCast polls the TV every four seconds. The on-screen time moves smoothly between responses. LumaCast saves the position confirmed by the TV as the bookmark.
- **Video streaming.** The app process hosts a local HTTP server. The server reads the next chunk ahead while sending the current one. The application buffers up to two 256 KiB chunks per connection. The TV can reuse a TCP connection for sequential range requests. The server handles pauses in reading the response body separately from the short timeout for the next HTTP request. LumaCast keeps the stream published while paused so the TV can resume. **Stop streaming** frees session resources and leaves the episode available to resume from its bookmark. Direct streaming of a compatible file requires no persistent FFmpeg process.
- **Remuxing.** For MP4 and MOV, LumaCast estimates space for the index from the duration, track count, and file size. Reserving space at the start of the file lets FFmpeg write the index without moving the media data it already wrote. LumaCast uses regular faststart if the estimate is unreliable or FFmpeg reports insufficient space for the index. It verifies the resolution, color parameters, and metadata in the resulting copy. For HEVC with PQ, HDR10+, and Dolby Vision, LumaCast also checks the video stream hashes.
- **Shutdown.** Each task has an owner. Closing the last window quits the app. On exit, LumaCast cancels imports and network tasks, removes folder subscriptions, withdraws the published stream, and stops the media tools it started.

## Version comparisons

### Library and metadata measurements against `cd0aaa8`

| Local operation | Before | After |
|---|---:|---:|
| Look up all 10,000 episode IDs with an empty row index | 90.48 ms | 4.92 ms |
| Update the durations of the last 100 episodes in that queue | 97.68 ms | 0.245 ms |
| ffprobe launches across four passes over 48 MKV files | 192 | 48 |
| Elapsed time across those four passes | 22.65 s | 5.31 s |

Queue figures are medians of three optimized Swift runs after a 2,000-row warm-up. They measure the store alone, excluding rendering and disk saves. The media comparison used a separate empty disk cache for each build and 48 copies of a two-second H.264/AAC clip. A wrapper counted launches of the bundled ffprobe. Each build read durations, listed tracks twice, then loaded full details in the same file order. Both builds needed 48 launches for the initial duration scan. Timings are from one run per build and depend on the machine. HDR files may require additional frame reads.

`scripts/test-http.sh --require-network` verifies 1,200 overlapping 64 KiB ranges from eight concurrent readers on loopback. All 75 MiB matched the source byte for byte. The test also checks a split header terminator at the 16 KiB limit and rejection of an oversized header.

### Version 1.17.1 verification

For a typical MKV with one H.264 video stream and selected audio converted to AC-3 5.1, LumaCast uses a 64-packet FFmpeg output queue. Audio encoding and writing the prepared file can run in parallel within the same process. This operation uses no additional worker processes.

On the full 47:21 episode of Better Call Saul S02E02, three consecutive runs of the same command with different output queue sizes took 17.119 s (64 packets), 21.670 s (default queue), and 17.096 s (64 packets). FFmpeg's peak memory use was 46.5–47.8 MiB with the larger queue and 44.1 MiB with the default. In a separate test through the application, the first frame was decoded over HTTP 15.14 s after the play command. On a replay with the prepared copy, the first bytes arrived in 0.028 s. These measurements used a local software receiver.

The output files had matching SHA-256 hashes for the complete H.264 video and AC-3 audio, identical timestamps for all 156,945 packets, the same audio encoder delay of 256 samples, and all six chapters.

### Version 1.17 verification

For two full episodes, measurements covered the interval from the play command to decoding the first frame from the published HTTP URL. LumaCast used a software UPnP receiver on the same Mac. The measurements exclude Wi-Fi transfer time and buffering on a physical TV.

| Source episode | First frame on a cold start | First bytes on a cached replay | Content verification |
| --- | ---: | ---: | --- |
| Better Call Saul S02E02, MKV, H.264 and LostFilm DTS 5.1, 47:21 | 21.76 s | 0.027 s | The complete video track matched by SHA-256. The Russian dub was preserved in AC-3 5.1. |
| Daddy's Daughters, episode 185, AVI, Xvid and MP3, 24:08 | 1.34 s | 0.025 s | All decoded frames matched. Audio remained in MP3. |

`scripts/test-formats.sh` creates short files for every supported extension and imports them through the library. For each published stream, the test requests the first and last bytes over HTTP, compares them with the file on disk, and decodes video and audio. For files with a known duration, it also decodes a frame from the middle. Separate checks cover the receiver rejecting a format and playback recovering after a corrupt file.

For MPEG-TS with 188-byte packets and Blu-ray M2TS with 192-byte packets, the HTTP server can serve the original bytes at the requested time. On a 47:21 synthetic M2TS, the first keyframe lookup for a seek to 20:00.2 took 0.33 s. A repeat request for the cached range took 0.0013 s. The client decoded video and audio from that range. The measurement ran on localhost.

### Version 1.16.2 verification

| Operation on the same Mac and file | Before optimization | After optimization |
| --- | ---: | ---: |
| Preparing a 47-minute MKV with 1080p H.264 and a selected DTS 5.1 track | 364 s | 22.0 s |
| Starting from the beginning after a server-side seek to 42:00, measured to the first HTTP bytes¹ | 21.35 s | 0.021 s |
| Server-side seek to 7.2 s when the selected keyframe is at the start of the episode¹ | 6.93 s and 4.31 GB written | 0.15 s and 0 bytes written |
| Preparing a 247 MB test MKV with Dolby Vision P8 and HDR10+, including full SHA-256 verification | 4.48 s | 1.83 s |
| Full scan of a local folder with 1,000 videos and 1,000 SRT files | 258 ms | 25 ms |

¹ Both columns used the same prepared episode with AC-3 5.1 audio. LumaCast tries the TV's native seek first.

In the first-play test, the client decoded the first frame over HTTP 22.73 s after the play command. The first bytes arrived in 0.028 s when reopening the cached copy. The full video track hashes matched for the source and prepared episodes. The network test ran on localhost with a software receiver.

### Version 1.16 verification

| Scenario | 1.15 | 1.16 |
| --- | ---: | ---: |
| Opening a list of ten 4K HDR10+ files with a cold metadata cache, including details for one selected file | 20 ffprobe launches, 10 frame reads | 11 ffprobe launches, 1 frame read |
| Preparing an MP4 from a 24-minute Xvid/MP3 test file, measured in bytes written to the output file | 264,845,494 | 133,984,106 |
| Polling the state of a software UPnP receiver over the first 20.4 seconds | 20 polls | 9 polls |

The media test used the bundled FFmpeg with the settings for each version. Write savings were measured at the file operation level. The prepared MP4 grew by about 1 MB because of unused space after the index. In both versions, the index preceded the media data, and the compressed audio and video matched by SHA-256. The measurements did not cover battery use while streaming to a physical TV.

### Version 1.15 verification

These measurements cover individual operations on the Mac. Each pair used the same inputs.

| Scenario | 1.14 | 1.15 |
| --- | ---: | ---: |
| Checking 27 empty AVI files with the bundled ffprobe | 27 launches, 2.48 s | 0 launches, 1.3 ms |
| Adding one episode on APFS to 64 seasons of 40 files | 66 directory identity checks, 1 directory enumeration | 3 directory identity checks, 1 directory enumeration |
| Updating durations for 24 episodes while searching 2,000 titles with 1,111 results | 48,000 repeated title reads, 73 ms | 0 repeated title reads, 4 ms |

The table performance test used a native NSTableView and an optimized build. Network tests checked HTTP requests over TCP on localhost, decoding of streamed fragments, and responses from a software UPnP receiver. Startup time on a physical TV was outside the scope of these measurements.

### Earlier verification

In the version 1.11 check on APFS, restoring a model with 1,024 manually added videos used 12 ms of main-thread time in each of the two final runs. The same scenario took 558–662 ms in 1.10.1. With FSEvents working, switching back to the window four times caused zero repeat scans of the 1,024 files. In the legacy AVI test, starting playback again after stopping reused the same prepared copy, and the TV connection received a new stream URL.

Measurements ran on Apple Silicon with macOS 27.2.1. The released 1.3 build and the 1.4 source were compared in the same scenarios. Polling tests used a software receiver. Metadata tests used real files and the bundled ffprobe. Model notification counts show how often the interface was notified about data changes.

| Workload | 1.3 | 1.4 |
| --- | ---: | ---: |
| ffprobe launches before the list renders when opening a library with 24 distinct HDR files and an empty cache | 48 | 2 |
| Total child process CPU time in the same scenario | 3.45 s | 0.14 s |
| ffprobe launches for eight concurrent metadata requests for the same Dolby Vision file with an empty cache | 16 | 2 |
| ffprobe launches for 100 repeated metadata requests for the same file with a warm cache | 0 | 0 |
| Model notifications over 12 seconds of playback | 67 | 11 |
| Status requests over 12 seconds of playback / pause | 11 / 6 | 11 / 2 |
| CPU time while adding six files to a tree of 64 directories with 2,560 episodes, using fallback monitoring | 1.40 s | 0.38 s |

Over 31 seconds of idle time with an empty library, the core of each version used about 0.013 s of CPU time. Sixty checks found zero active child processes. In a separate test with 3,000 entries, both versions saved the position twice in 19 seconds of playback. This wrote about 254 bytes, and the 528 KB queue file stayed unchanged. These measurements ran without a window.

A separate check used the application window with an empty queue and a content size of 1,120 × 710 points. The test window used the production SwiftUI and AppKit components and rendered once offscreen. TV discovery was stubbed. Over 12.6 s of idle time, the process used 0.0103 s of CPU time in 1.3 and 0.0111 s in 1.4. The checks found zero child processes in either version. The process's physical memory footprint increased from 40.8 to 44.4 MiB. The test did not measure memory use while streaming a movie or energy use during actual viewing.

A cold HDR sample requires two ffprobe launches for stream and frame metadata. After the window opens, LumaCast may analyze other visible episodes. Timing figures apply to the specific test run. Estimating battery use for a full-length movie requires a separate measurement.

## Distribution contents and verification scope

The original distribution included the Xcode project, source code, icon, build and test scripts, small test clips with their generation code, and one built app. The repository contains the project, sources, icon, scripts, and test fixtures. Running `scripts/build-app.sh` produces `dist/LumaCast.app`, which bundles the media libraries and their licenses. A dependency check of both bundled tools in the original distribution found that they required all 92 dynamic libraries, taking up about 72.5 MiB on disk in total. Local Xcode and Finder state, test builds, and caches were kept outside that distribution. In version 1.4, the main executable shrank from 3.51 to 3.17 MB. The codec set stayed the same.

Verification covers restoring the legacy queue, folder operations, file changes on disk, session control, drag and drop, HTTP ranges, audio selection, SRT, HDR, and canceling media preparation. A physical TV and sustained movie streaming over a home network were outside the scope of these measurements. The test environment restricted opening a local TCP port and accessing the system FSEvents service. Fallback monitoring was tested separately on a real file system. In version 1.8, the full network test also passed over TCP on the Mac's loopback interface. For 120 sequential 64 KiB range requests, version 1.8 used four TCP connections, compared with 120 in version 1.7. Data integrity was verified byte for byte. Run `scripts/test-http.sh --require-network` on a Mac with an available local port for the full network test.
