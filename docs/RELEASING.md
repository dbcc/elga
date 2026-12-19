# Manual release checklist

Elga Camera does not use an automated release workflow. Releases are prepared
and published manually.

1. Confirm the working tree contains only the intended release changes.
2. Move relevant entries from `Unreleased` in `CHANGELOG.md` into a versioned
   section using an ISO date.
3. Run the required checks from `CONTRIBUTING.md`.
4. Exercise NV12, P010, YUY2, I420, RGB24, and MJPEG where the hardware exposes
   them. Test minimize/restore and repeated fullscreen transitions.
5. Stage a fresh directory with just these files for the base viewer.

   - `elga-camera.exe`
   - `LICENSE`
   - `README.md`
   - `THIRD_PARTY_NOTICES.md`
   - `licenses/` from the viewer build, including the Odin and curl dependency notices

   Keep settings, screenshots, debug files and local NVIDIA packages out
   of this directory. The [video add-on](VIDEO_ENHANCEMENTS.md) needs a
   separate distribution review before publishing any SDK-linked binary.

6. Check the release files for local build paths and generate a checksum.

   ```powershell
   .\scripts\check-release-paths.ps1
   Get-FileHash .\build\elga-camera.exe -Algorithm SHA256
   ```

7. Create an annotated semantic-version tag and push it.
8. Publish the release directory as a ZIP with its checksum and changelog.
   Provide the corresponding source from the same tag alongside it, including
   build scripts and the exact sources needed to rebuild vendored libraries.
   Verify that the source download works and reproduces the build.

Unsigned local builds may trigger Microsoft Defender SmartScreen. Do not claim
that a release is code-signed unless its signature has been verified.
