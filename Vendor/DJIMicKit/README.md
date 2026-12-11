# DJIMicKit

Standalone Swift 6 package for discovering DJI Mic Bluetooth LE transmitters (verified on DJI Mic 3) and detecting hardware button toggles over pure BLE GATT — no MFi entitlement, no Classic RFCOMM, no pairing, and no handshake writes required.

## Modules

- **`DJIMicProtocol`** (cross-platform: iOS 16+, macOS 13+, Linux): Pure Swift DUML binary frame parser, verified CRC-8/CRC-16 calculators, telemetry & device-info decoders, advertising matcher, and the `DJIMicButtonDetector` edge-transition state machine.
- **`DJIMicKit`** (re-exports `DJIMicProtocol`): Adds `DJIMicDevice`, `DJIMicConnectionState`, `DJIMicEvent`, and on Apple platforms (`CoreBluetooth`), the `@MainActor` `DJIMicMonitor` with opt-in `CBCentralManager` creation and exponential-backoff auto-reconnect.

## Verified DJI Mic 3 BLE Protocol

Verified against 160 real GATT notifications captured from a DJI Mic 3 (`DJI Mic 3 TX-f8a77d`):

| Property | Value |
|---|---|
| Transport | Standard BLE GATT (CoreBluetooth) |
| Advertising | Device name `"DJI Mic ..."` or service `0xFFF0` + manufacturer ID `0x08AA` |
| Service UUID | `0000FFF0-0000-1000-8000-00805F9B34FB` (`FFF0`) |
| Notify Characteristic | `0000FFF4-0000-1000-8000-00805F9B34FB` (`FFF4`) |
| ATT MTU | `> 52` bytes (CoreBluetooth auto-negotiates ~185 bytes; 20-byte truncated packets are rejected cleanly) |
| DUML Header CRC-8 | Reflected poly `0x8C` (`0x31`), init `0x77`, over bytes `0..<3` -> `pkt[3]` |
| DUML Frame CRC-16 | Reflected poly `0x8408` (`0x1021`), init `0x3692`, over bytes `0..<(len-2)` -> last 2 LE bytes |
| Telemetry Frame | 48 bytes (`0x30`), `cmdSet = 0x5B`, `cmdID = 0x03`, `pkt[14] = 0x02` (1 Hz + immediate push on press) |
| Button / Record Bit | `pkt[23] & 0x10` (`0x01` idle <-> `0x11` recording) |
| Device Info Frame | 52 bytes (`0x34`), `cmdSet = 0x5B`, `cmdID = 0x03`, `pkt[14] = 0x01` (serial + short TX ID) |
| Heartbeat Frame | 14 bytes (`0x0E`), `cmdSet = 0x5B`, `cmdID = 0x04` |

## Info.plist Requirement (iOS / macOS)

Add `NSBluetoothAlwaysUsageDescription` to your app's `Info.plist`:

```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Connect to your DJI Mic transmitter to start and stop recording with its hardware button.</string>
```

`DJIMicMonitor` never instantiates `CBCentralManager` inside `init()`. Bluetooth permission is only requested once your app calls `setEnabled(true)`, `startScanning()`, `connect(to:)`, or `connectSaved(uuid:name:)`.

## SwiftUI Example

```swift
import DJIMicKit
import SwiftUI

struct MicControlView: View {
    @StateObject private var mic = DJIMicMonitor()
    @State private var toggleCount = 0

    var body: some View {
        VStack(spacing: 12) {
            Text("State: \(String(describing: mic.connectionState))")
            Text("Button toggles: \(toggleCount)")

            Button("Scan for DJI Mic") {
                mic.startScanning()
            }

            List(mic.discoveredDevices) { device in
                Button(device.name) {
                    mic.connect(to: device)
                }
            }
        }
        .task {
            for await event in mic.events {
                if case .buttonToggled(let isRecording, _) = event {
                    toggleCount += 1
                    print("Mic button toggled -> recording=\(isRecording)")
                }
            }
        }
    }
}
```

## Building & Testing

```bash
swift build -Xswiftc -strict-concurrency=complete
swift test
```

## License

MIT — see [LICENSE](LICENSE).
