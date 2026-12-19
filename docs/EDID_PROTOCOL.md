# 4K X device settings and EDID protocol

This interoperability implementation for the Elgato 4K X uses Windows
interfaces and the card's RTICE protocol. Only programming an internal EDID
depends on the 4K Capture Utility installation. No vendor DLL or preset is
distributed with Elga. The protocol is isolated from the Windows COM bindings
in `src/edid.odin` and `src/edid_windows.odin`.

## Source and extension binding

The controller is opened from the exact `IMFMediaSource` activated for capture.
The selected source must identify as a 4K X. EDID access is enabled only when
its Media Foundation symbolic link contains Elgato VID `0FD9` and a known
EDID-capable 4K X PID (`009B` or `009C`); both `Elgato 4K X` and
`Game Capture 4K X` friendly-name variants are accepted. `IKsTopologyInfo`
enumerates every node. A node is accepted only when an
`IKsControl` instance reports GET and SET basic support for properties 1 and 2
of extension set `{961073C7-49F7-44F2-AB42-E940405940C2}`. No fixed topology
node number or preferred node order is assumed. Each supported node is checked
for protocol identification and mode readback. If none verifies, the first
supported node is retained only for explicit read retries; mode writes remain
disabled.

Each property transfer queries `IKsTopologyInfo`, creates a fresh `IKsControl`
node instance, performs one `KsProperty` call, and releases both interfaces.
This mirrors the vendor transport and avoids relying on driver state attached
to a reusable node instance.

## Transfer framing

- The inner request is a four-byte little-endian command followed by its
  optional payload. It must be wrapped in the RTICE service framing below;
  sending the inner bytes directly makes the connected card time out.
- For the short frames used here: service byte, one-byte body length, two
  zero bytes, inner request, checksum. The body length includes the two zero
  bytes and inner request. The checksum makes the sum of all bytes zero modulo
  256. Service is `A0` for protocol identification and `A1` for mode GET/SET.
- Replies use the same service/length/checksum framing. The decoder verifies
  all three, rejects a complemented service (device error), and removes the
  two prefix bytes before returning the command result. For extended replies
  the high bit of byte 1 is set. The remaining seven bits and byte 2 give a
  big-endian body length of at least 128. The frame is four bytes longer
  than this length. There is one prefix byte and payload still starts at
  offset 4. Firmware and 128-byte EDID reads start with `A1 80 81 00`.
- SET property 2 receives the request length as a little-endian `u16`.
- SET property 1 receives the request bytes.
- GET property 2 returns the response length as a `u16`. Zero means the
  response is not ready and is polled at 10 ms intervals for at most 100 polls.
  The vendor transport ignores this call's `BytesReturned`; zero is therefore
  tolerated for compatibility when the two-byte length field is valid,
  while partial and oversized nonzero counts are rejected.
- GET property 1 is offered a 512-byte buffer, matching the inspected vendor
  transport. The announced length must match the command's expected response;
  the driver byte count may be that logical length or the fixed 512-byte XU
  transfer, but it may never be shorter than the response or exceed the buffer.
- Cancellation is checked between synchronous KS calls. The one-second polling
  bound does not and cannot cancel a driver call already executing.

Identification and mode reads return four-byte little-endian values on the
connected 4K X, not one-byte responses. Command `0x67` identifies the
protocol and must return version `4`. It is executed before a mode read or a
write. Command `0x4E` reads the mode. Command `0x4D` writes a four-byte
little-endian device value. Device values are Internal `0`, Display `1`, and
Merged `4`.

## Wire evidence (2026-09-11)

The initialized vendor library resolves AT command dispatch through virtual
method RVA `0xC9E70`, protocol framing through `0x43CD0`, response parsing
through `0x49CC0`, and additive checksum generation through `0x20ED0` in
the installed `RTK_IO_x64.dll` (2024-04-08 build). The previously inspected
inner-command builder alone omitted this protocol layer.

Direct Windows KS reads on the connected PID `009B` device, node 3:

| Operation | Request (property 1 SET) | Reply (property 1 GET) |
| --- | --- | --- |
| Protocol version | `A0 06 00 00 67 00 00 00 F3` | `A0 06 00 00 04 00 00 00 56` |
| Current mode (Merged) | `A1 06 00 00 4E 00 00 00 0B` | `A1 06 00 00 04 00 00 00 55` |

Both requests announce length 9 through property 2. Data GET offers 512 bytes
and the driver returns 9 meaningful bytes. The original raw request reproduced
the timeout on the same source; the framed request returns immediately.
SET framing derived from the same dispatch is `A1 0A 00 00 4D 00 00 00`
followed by a four-byte mode and checksum. Hardware SET acceptance followed
verified read-only identification and mode readback. Merged → Display → Internal
→ Merged all returned `Applied` with matching separate GET responses. Each new
diagnostic process also read the previously selected mode successfully. SET
replies contained the four-byte mode:
`A1 06 00 00 01 00 00 00 58` for Display,
`A1 06 00 00 00 00 00 00 59` for Internal, and
`A1 06 00 00 04 00 00 00 55` for Merged. Original Merged mode was restored.

Read-only identification and mode commands follow the vendor transport's
three-attempt behavior. Mode writes remain single-shot and are never retried.
A malformed reply to a read-only command is retried within the same three
attempts: shortly after streaming started, the card has answered a protocol
query with `64 04 F0 0C 06 00 00 00 00`, which is not an RTICE frame.

SET is enabled only after `0x67` and `0x4E` both succeed with recognized
values. A requested value is confirmed only by a separate post-write protocol
check and `0x4E` readback. A different recognized value is a mismatch and is
reported as the actual mode. A failure after the data write is uncertain: the
selection is cleared, capture is re-opened, and the write is never repeated.

## HDMI color range

The same transport carries the HDMI input color range setting. These commands
come from Elgato Studio 2.0.0.2396: `EGAVDeviceSupport.dll` maps its
`EGAVDS_COLOR_RANGE` values onto `AT_Set_ColorRange` and
`AT_Get_ColorRange_Setting` in the shipped `RTICE_SDK_x64.dll`. Every RTICE SDK
command passes the vendor transport flag that selects service `A1`. Only the
transport's own `0x67` probe uses `A0`.

| Setting | Studio name | Device value |
| --- | --- | --- |
| Auto | `BYPASS` | `0` |
| Expand (limited to full) | `EXPAND` | `3` |
| Shrink (full to limited) | `SHRINK` | `4` |

- GET: command `0x91` with one payload byte, `01`. The setting is the first
  reply byte. The vendor reads only that byte, and the decoder accepts a reply
  of one to four bytes.
- SET: command `0x7C` with two payload bytes, `01` and the device value. The
  card acknowledges with an empty body (`A1 00 5F`), so the decoder accepts a
  frame whose length byte is zero.

Color range writes follow the mode rules: they are enabled only after a verified
read, sent once, and confirmed by a separate read. Unlike a mode change, a
color range change doesn't interrupt the HDMI signal, so no outcome reconnects
capture. An uncertain write marks the setting unknown until the next read.

Wire evidence on the PID `009B` card, 2026-10-17, while capturing:

| Operation | Request | Reply |
| --- | --- | --- |
| Read (Auto) | `A1 07 00 00 91 00 00 00 01 C6` | `A1 06 00 00 00 00 00 00 59` |
| Read (Expand) | same | `A1 06 00 00 03 00 00 00 56` |
| Set Auto | `A1 08 00 00 7C 00 00 00 01 00 DA` | `A1 00 5F` |
| Set Expand | `A1 08 00 00 7C 00 00 00 01 03 D7` | `A1 00 5F` |

Auto to Expand, Shrink, and back to Auto passed in three consecutive runs, each
confirmed by a separate read with no capture source errors.

## Studio settings and information

The following mappings come from the installed Studio 2.1.0.3791 libraries
and read-only checks on PID `009B`, revision 2, firmware 25.02.10. The
card reported no signal. HDMI timing and HDR metadata for an active signal
use synthetic test fixtures. No new hardware writes were exercised.

| A1 command | Meaning |
| --- | --- |
| `77` | MCU version as ASCII digits in a 128-byte payload |
| `50` | USB serial with a little-endian 32-bit length |
| `40` | USB link. Values 0, 1, 2 represent 480 Mbps, 5 Gbps and 10 Gbps |
| `38`, `37`, `65` | Signal stable flag, HDMI timings, HDR metadata |
| `90`, `1F` | HDR tone mapping preference GET and SET. One byte, 0 off or 1 on |
| `52`, `51` | Read or replace the 32-byte customer settings block |
| `1B`, `1C`, `5B` | Read and write codec registers, set routing GPIO |
| `54` | Read the internal EDID in four 128-byte chunks by little-endian offset and length |

The worker reads a snapshot when Device settings opens or the user requests
Refresh. Asynchronous samples continue during these reads. On the connected
card three refreshes each delivered 42–45 frames at 4K60 with no source errors.
Only one request can be pending. The worker drains the reader for a setting
change and resumes sampling afterward unless EDID renegotiation requires a
fresh session. Generation checks discard stale results and pending drafts.

**Picture.** The active source's `IAMVideoProcAmp` supplies the range, step,
default and current values. Writes require manual mode and a valid step.
The connected card reported 0–255 with step 1 and default 128 for brightness,
contrast, hue and saturation.

**Audio.** Register 1 at I2C address `4A` must identify a CS42L51. The
short GET request payload `00 4A 01 00 01 01 00` returned `01 D9 00 00`.
The driver accepts ordinary short framing for this read. Other codecs are
unsupported. Routing and gain update the live mixer, check its register
values and re-read the settings block before committing it once. Byte 0 is
HDMI (0) or analog (1). Byte 2 is analog gain. All other bytes are preserved
and the complete block is read back. A partial failure can leave the live
mixer different from the saved preferences.

**Internal EDID.** Validate the digital input header, EDID version, extension
count including the HDMI Forum override, total size and every 128-byte block
checksum. Profile export uses the active card. The optional writer loads
`RTICE_SDK_x64.dll` from the 64-bit Program Files installation of Elgato
4K Capture Utility. It requires Internal mode, a current profile matching the
one reviewed by the user, and matching serial and EDID through both the SDK
and Media Foundation. The SDK's `AT_EDID_Flash_Set_table` handles slot zero.
An independent read compares the result. Unconfirmed writes trigger a
reconnect and a persistent warning. Never retry a write automatically.

## Test fixtures

`src/edid_test.odin` models the length/data properties and records every framed
packet. It covers all device-value mappings for both settings, exact SET
framing, the captured color range packets, retry of the captured non-RTICE
reply, protocol-version
rejection, unknown modes, polling exhaustion, oversized and truncated
responses, unsupported property capabilities, cancellation, pre-write failure,
uncertain write failure, readback mismatch, single-operation mailbox behavior,
stale generation rejection, stale window messages arriving before a newer
result, retry after an error, and minimize during an active operation.

The application hardware smoke test also passed all three mode changes through
the real UI mailbox and capture worker, reopening 3840x2160 NV12 capture at
144.001 FPS after each change. It received new video samples with zero source
errors, completed asynchronous minimize/restore and refresh, and shut down
cleanly. Its UI timer drove every stage; rendering resumed after window restore.
Physical unplug/replug and shutdown specifically during an active transaction
remain pending hardware acceptance cases.

The one-off probe and automatic mode-cycling hooks used for this investigation
have been removed from application code. Captured wire fixtures remain in the
test suite. To repeat hardware acceptance with the normal app:

1. Open **Settings → Device settings → EDID** and record the current
   **Input EDID mode**.
2. Select each of Display, Internal, and Merged, allowing capture to recover
   after each signal interruption. Use **Refresh** to confirm readback.
3. Restart the app and confirm that it reads the last selected hardware mode.
4. Minimize and restore the window, then refresh the mode again.
5. Restore the original mode. Exercise unplug/replug and shutdown during a
   transaction separately; do not automatically retry an uncertain write.

Device access may require running the app outside the development sandbox.
