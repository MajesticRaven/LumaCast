# LumaCast for macOS

LumaCast streams local movies from a Mac to a TV over UPnP/DLNA. It targets the Samsung QE55S92CATXXH (OLED S92C) and runs on Apple Silicon with macOS 27.0 or later. The build was verified in Xcode 27.2.

## Build and run

1. Install Xcode. If you need a new media payload, run `brew install ffmpeg`.
2. Open `LumaCast.xcodeproj`, select the **LumaCast** scheme, and set the destination to **My Mac**. Press **⌘R** to build and run, or **⌘B** to build.
3. If prompted, grant LumaCast access to the local network. The Mac and TV need to be on the same network and able to reach each other.

To build from the terminal, run `scripts/build-app.sh`. The script builds the same Xcode scheme in the Release configuration and places the verified app at `dist/LumaCast.app`. Open it from Finder.

By default, the build looks for media tools in this order.

1. An explicit `LUMACAST_MEDIA_PAYLOAD` directory with `Tools`, `Frameworks` and `ThirdParty`.
2. `Vendor/MediaTools` in the project.
3. `Prebuilt/LumaCast.app` in the project.
4. `/Applications/LumaCast.app`.
5. A complete `.build/MediaTools` cache, created from the local Homebrew tools if missing.

To deliberately override these choices and refresh the cache from Homebrew, run `LUMACAST_REFRESH_MEDIA_TOOLS=1 scripts/build-app.sh`. The script stages and checks both tools before swapping the cache. To refresh just the cache, run `python3 scripts/prepare-media-tools.py --refresh .build/MediaTools`. To select that cache on later builds, use `LUMACAST_MEDIA_PAYLOAD="$PWD/.build/MediaTools" scripts/build-app.sh`. The build report and Settings show the selected source, actual versions and architectures. Settings also shows the Git revision, working tree state and source fingerprint. Builds without Git retain the fingerprint.

Open settings with the gear next to the TV button at the top of the window, **LumaCast → Settings…**, or **⌘,**. The appearance options are **Dark** (default), **Light**, and **System**. Changes take effect immediately and persist across launches. **Application** shows the LumaCast version and build number.

In **Playback settings**, you can choose a subtitle language, rewind by 5 or 10 seconds when resuming, and set the rule for marking videos as watched. By default, an episode resumes at its exact saved position and is marked as watched when it finishes. The alternative rule also marks an episode as watched if you manually stop it in the final two minutes. Short videos must play for at least half their duration.

Under **Next episode**, choose whether to play the next unwatched episode immediately, show a 10-second countdown, or stop. During the countdown, you can select **Play now** or **Cancel**. Updates preserve your existing autoplay preference.

## Series folders

In the main queue, choose **+ → Link Folder and Auto-Update…**. The same command is available under **Manage folders** in the sidebar and through **⇧⌘O**. Click **Browse…**, select the series folder, and confirm, or paste a path such as `~/Movies/My Series`. Then click **Link**. LumaCast lists episodes from the folder and its season subfolders. New files appear automatically, and deleted files disappear. If the drive disconnects, LumaCast keeps the list and playback positions until it reconnects. When you change the path manually, LumaCast warns you if episodes or the current bookmark would be lost. Moving an episode in Finder between two linked folders on the same drive preserves its position and settings.

Open a series in the sidebar. The **Continue watching** button appears above the episode list with the title and position of the last episode you watched. For example, if you stopped episode 20 at 05:23 and then selected episode 70, the button resumes episode 20 from the saved position. Each movie and episode keeps its own playback position. In the details pane on the right, use **Resume from …** or **From the beginning** for a partially watched video. For example, after switching from a movie to a series, you can select that movie again and resume from its bookmark. If you have yet to choose a TV, the device list opens.

To find an episode, enter part of its title or the number from its filename in the search field above the list. The button next to it filters the list to unwatched episodes. LumaCast remembers the search, filter, and scroll position for each folder. **Continue watching** stays available even if the current episode is hidden by the filter.

Each folder has its own watch history. When you quit normally, LumaCast saves expanded branches, the open folder, the selected episode, and the playback position. After relaunching, playback starts when you select a video to play. The TV keeps playing the current episode while you browse another folder. Autoplay stays within the series you are watching. When an episode ends, LumaCast offers the next one from the same folder if one is available.

A **circled checkmark** appears on the right of an episode when it finishes. The mark persists after you quit LumaCast or restart the Mac. To change it manually, right-click the row and choose **Mark as Watched** or **Mark as Unwatched**. If you mark the current episode as watched, **Continue watching** offers the next unwatched episode. If you finish every available episode, the button reappears when the next episode is added. Deleting a file clears its mark and saved position. LumaCast retains the watch history if the drive is temporarily disconnected.

Use the sliders button labeled **Folder settings** above the list to choose audio and subtitle tracks for the entire series. The menus list tracks available in every video in the folder. The track number can vary between files. Folder settings apply to episodes without a manual track selection. If a new episode lacks the saved audio track, it uses automatic selection. Subtitles appear when enabled for the episode. Choose **App default** to use the application settings for subtitles or the next episode. The main queue has its own **Queue settings**.

To create a manual collection, choose **New Folder…**. Use **Location in LumaCast** to set its parent folder. To move an episode that is already in the library, choose **Move to Folder** from the row's context menu. To remove a manual collection, choose **Remove from Library…**. For a folder on your Mac, choose **Unlink Folder…**. Both actions keep the videos on disk and remove that folder's watch history from LumaCast. After an update, the former queue is available as **Main queue**.

## Saving and recovery

A warning stays visible if the library cannot be saved. Check free space and permissions, then use **Retry**. On quit, **Stay** keeps the library open for edits. **Quit Without Saving** leaves unsaved edits behind. A newer library format in either copy blocks writes. If a damaged list has no readable rows, check the video count and linked folders before choosing **Use Backup**. Keep copies of both files before attempting manual recovery.

Missing manual videos have a **Locate File…** action. If an import skips files, check the reported names and reasons, then repeat the import after fixing access. Existing files in the destination are skipped. A failed track scan names the file and offers **Retry**.

## Playback

- To import existing videos once, choose **+ → Add videos to queue…** (**⌘O**). In a manual folder, the command is **Add videos to folder…**. The picker accepts files and folders in the same selection. When you open a known episode from Finder, LumaCast opens its library entry and saved position. You can also drag a video or folder into the window to import an episode or a season once. Episodes imported from a folder are sorted by number. To move a row, drag it by its handle. On a trackpad, swipe left with two fingers to remove a row or right to move it. The same actions are available from the row's context menu and the **Queue** menu. Removing a video from the queue keeps the original file on disk.
- Click **Choose a TV** and select your receiver. Double-click a video in the list to play it. If the TV is already playing another movie, LumaCast asks you to confirm the switch.
- To choose a language or dub, select the movie and open **Audio track** under **Audio and subtitles**. The menu shows the language, title, and codec for each track when the file contains that information. LumaCast may prepare a temporary container copy to stream the selected audio track. Changing the audio track preserves the playback position.
- Subtitles are off by default for movies and episodes. In the movie details, open **Audio and subtitles**, choose a track under **Subtitle language**, and turn on **Subtitles**. You can also change the language while playing. If there is no manual track selection for an episode, LumaCast uses the folder or application language. If the file contains no matching track, the TV selects the track. When you choose a specific language, LumaCast sends only the selected subtitle track. This choice is saved for the video across launches. When subtitles are off, LumaCast excludes embedded tracks, including forced tracks, and any attached SRT. Removing embedded tracks may require a temporary copy and free disk space on the Mac. During playback, LumaCast applies the selection to the current episode and preserves its position and pause state.
- For a separate subtitle file, click **Choose SRT…**. LumaCast supports UTF-8, UTF-16, and detectable Windows-1251. If the file cannot be read, the previous selection remains active. To switch back to an attached file after selecting an embedded track, choose **External SRT** in the language menu. The file stays attached when subtitles are off. Burned-in subtitles remain visible regardless of this setting.
- The playback controls and timeline control the TV. **Pause** keeps the connection active. **Stop streaming** frees the resources for the current session and saves the playback position. Click the current time or press **⌘J** to jump to a position such as **05:00**. If the TV rejects the command or its position stays the same, LumaCast prepares a stream from the nearest preceding keyframe without re-encoding. The timeline shows the position within the full movie. LumaCast checks disk space before copying. You can cancel preparation and return to the current stream. The TV may keep playing during a brief connection loss. When the connection resumes, LumaCast checks the playback position. After a disconnect, it verifies the TV's identity. If the previous address now belongs to another TV, LumaCast asks you to choose a device. The queue is stored in `~/Library/Application Support/LumaCast/queue.json`. The adjacent `queue.json.position` file holds an interim playback position, and `queue.json.backup` holds the previous saved copy of the library.
- To hear a line again, use **Back 10 seconds** next to Play or press **⌥←**. If seeking with the remote moved playback back by more than one minute, the **Return to …** button below the timeline takes you back to the previous position.
- By default, LumaCast keeps the Mac and its display awake while the app is open. In settings, choose **Only while streaming** to keep the Mac awake while preparing and playing a video and allow it to sleep during a pause. **Match macOS** always follows the system sleep settings. You can lock your Mac manually in any mode.
- File details show the resolution and original color format. LumaCast identifies WEB-DL 2160p from the actual streams. The TV switches to the supported picture mode automatically. Use the TV's own information screen to confirm the mode.

When preparation stops advancing, choose **Keep Waiting** or **Cancel preparation**. Temporary writes keep a 256 MiB reserve. A frozen TV clock with no video transfer for 20 seconds offers a restart. Pausing the TV suppresses this check.

## Picture and sound

LumaCast streams video at its original resolution. If the TV supports the file and selected tracks, LumaCast streams it directly.

The library recognizes MKV, MK3D, MP4, M4V, MOV/QT, AVI, DivX, WebM, FLV, F4V, WMV, ASF, OGV, 3GP/3GPP, 3G2/3GPP2, MXF, DV, IVF, RM, and RMVB. Supported MPEG formats include MPG, MPEG, MPE, M1V, M2V, VOB, TS, TP, TRP, M2T, MTS, and M2TS. You can also open raw H.264 (`.h264`, `.264`) and HEVC (`.hevc`, `.h265`, `.265`) streams. A stream without a time index may lack duration and seeking support. To open a video from an ISO image, mount the image in Finder and select the video inside.

Protected videos require the provider's player. Playback of HDR, interlaced, and stereoscopic sources depends on whether the TV supports their codecs and picture parameters.

After stopping or switching, LumaCast can keep one prepared episode of up to 6 GiB for five minutes if enough disk space is available. If you return to that episode with the same audio and subtitle selections, playback uses the prepared copy. Quitting removes the copy.

| Source | Streaming behavior |
| --- | --- |
| SDR | Direct streaming preserves color and dynamic range. Older files may lack color metadata. |
| HDR10, HDR10+, HLG | The TV receives the original video stream. LumaCast verifies color parameters and metadata when preparing the container. For HEVC HDR, it also compares the entire video stream. |
| Dolby Vision | LumaCast streams directly to receivers that support the file's profile. When selecting audio in supported single-stream variants, it verifies that the RPU and Dolby Vision parameters are preserved. For separate enhancement-layer tracks, LumaCast can stream the original file. |
| Dolby Vision on Samsung S92C | The compatible base layer determines the result, such as HDR10+, HDR10, or HLG. LumaCast reports a limitation for Dolby Vision Profile 5 without a compatible base layer. |
| Multiple audio tracks | **Auto** uses the default audio track or the first track if none is marked as default. On the Samsung S92C, LumaCast converts selected DTS, TrueHD, AMR, QCELP, or WMA 1 audio to Dolby Digital (AC-3) for six output channels or AAC for fewer channels. It copies compatible video without re-encoding. |
| Xvid and DivX in AVI on the S92C | If MP4 supports the selected tracks, LumaCast tries remuxing first and preserves the video stream. |
| Incompatible SDR video on Samsung | If the TV rejects the format, LumaCast tries another container when possible. It can convert eligible files to H.264/AAC, including WMV2, FLV1, Theora, RV10, and BT.709 ProRes 422. For ProRes known to be incompatible with the S92C, LumaCast prepares the compatible copy immediately. The video keeps its original resolution, although re-encoding may change picture detail. You can cancel preparation. |

The verification build is signed locally. Xcode produces its own local build from the source project.

## Local error log

In Finder press **⇧⌘G**, enter `~/Library/Logs/LumaCast/` and open `errors.log`. To see the latest 30 entries in Terminal, run `tail -n 30 ~/Library/Logs/LumaCast/errors.log`.

The main app writes a session marker with its version and build at launch. Look for `ERROR` around the time of a problem. The timestamps use UTC. Each entry identifies the operation, source file and line, and a numeric code when available. For example, `playback.start code=714` means the TV rejected the video format. When reporting an issue, include the nearby lines and what you were doing.

The log stays on your Mac. It omits media names, file paths, TV addresses, command output and raw error messages. It covers handled errors in playback, TV communication, media processing, streaming and the library. It is not a crash report. At 256 KiB the log rolls over, keeping the newest complete entries from the last half. Quit LumaCast before deleting the file to clear its history.

## Project architecture

The [architecture and verification notes](Docs/Architecture.md) describe the window, library, TV session, and media processing, including which tasks stay active during playback and how much resource use was reduced.

## Tests

Run the following commands from the project root.

```sh
scripts/test-media.sh
scripts/test-formats.sh
scripts/test-upnp.sh
scripts/test-http.sh
scripts/test-session.sh
scripts/test-power.sh
scripts/test-tool-lifecycle.sh
scripts/test-appearance.sh
scripts/test-localization.sh
scripts/test-queue.sh
scripts/test-folder-browser.sh
scripts/test-series-directory.sh
python3 -B -m unittest -v Tests.Integration.test_logging
```

`scripts/test-http.sh --require-network` also requires an available TCP port on the loopback interface. The command and recovery tests use a software receiver. `Tests/Integration/Fixtures` contains short synthetic HDR10+ and Dolby Vision clips and the code that generates them. To test a physical TV manually, play an HDR clip and compare the picture mode shown on the TV with the mode used for an SDR clip. To diagnose seeking with the remote, open Console on macOS and find LumaCast events in the `media-http` category. The events show whether the TV requested a time-based seek and whether the request included a byte range. For supported MPEG-TS files, the server finds keyframes on demand. Other containers support byte-range requests.

`scripts/prepare-media-tools.py` collects information about the media components and their licenses. The built app keeps that information in `Contents/Resources/ThirdParty`.

## Local Git identity

After cloning, create a `.env` file in the project root with `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL`, `GIT_COMMITTER_NAME`, and `GIT_COMMITTER_EMAIL`. Git ignores this file. Use a project name and email address for both the author and committer. Git uses these values when they are exported to its environment.

```sh
(
  set -a
  . ./.env && git commit
)
```
