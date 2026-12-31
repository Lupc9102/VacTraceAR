# VacTrace AR

An iPhone **RoomPlan + AR** vacuum coverage tracker. Scan your room with Apple RoomPlan so walls are straight and beds/sofas/cabinets are cut out automatically, drag a box on screen over your vacuum head to auto-measure it on the floor plane, and watch the translucent blue floor clear as you vacuum — including sideways thin slices, diagonal bands, and corner pivot rotations.

## What's New in v2

- **Apple RoomPlan Floor Plan (`RoomCaptureSession`)**: Straight architectural walls + automatic `CapturedRoom.Object` subtraction for beds, sofas, wardrobes/cabinets, and appliances (ignores wall-mounted TVs and floating objects), with a live **Cut out tables & chairs** toggle. Shares one continuous `ARSession` with RealityKit (`pauseARSession: false`) so world coordinates stay locked with zero drift.
- **Fixed Translucent Blue Overlay**: True premultiplied-alpha texture rendering (~29% see-through blue) so you can clearly see your floor underneath. Defaults to **Blue → Clear** (bare floor revealed once vacuumed), with instant `Blue → Green` and `Heatmap` toggles.
- **Draw-a-Box Tracking (`VNTrackObjectRequest` + Ground-Plane Projection)**: Drag a box directly over your vacuum head on screen — the 4 corners raycast onto the locked floor plane to calculate exact real-world width × depth automatically. Tracks the box with Apple Vision while running constrained LiDAR-elevation 2D PCA *inside* the tracked box for exact rotation (straight wide vs 90° thin slice vs 45° diagonal).

## Features

- **LiDAR Floor Scan (with Plane Fallback)**: Automatically isolates the dominant floor plane using `ARMeshAnchor` `.floor` classification + horizontal `ARPlaneAnchor` fusion (rejecting elevated tables/beds/counters) and fills tiny seams around walls and furniture.
- **Photo Head Setup**: Pick a photo from your library or snap one live. On-device Vision foreground masking (`VNGenerateForegroundInstanceMaskRequest`) cuts out the head, extracts its silhouette contour & dominant RGB color for tracking, and warns you when a 3/4 angled product photo should use the clean **Swivel T-Head** footprint instead of an inflated silhouette.
- **Exact Swept-Polygon Coverage Engine (2 cm grid)**:
  - Straight forward push clears the full active nozzle width.
  - Turned 90° sideways clears only a thin slice matching nozzle depth.
  - Diagonal push clears the exact tilted band ($W|\cos\alpha| + D|\sin\alpha|$).
  - Rotating / pivoting in place sweeps the curved arc between frames using adaptive substepping.
  - Concave photo silhouettes preserve notches via scanline even-odd rasterization.
  - Stroke-break detection avoids fake streaks when lifting or jumping.
  - Multi-pass stroke tracking counts back-and-forth passes without falsely counting hovering in place.
- **4 Tracking Modes**:
  - **LiDAR Auto**: Masks LiDAR depth to the locked floor plane, clusters elevated ground-hugging objects (`1.4–18 cm`), scores by physical dimensions + photo color + temporal continuity, and extracts exact world-space yaw via 2D PCA. Tap the head in AR to lock onto it.
  - **Aim Reticle**: Point crosshair at the head on the floor; auto-aligns perpendicular to travel, matches phone yaw, or locks manual angle.
  - **Wand Clip**: Clip/hold phone against the vacuum handle with adjustable swivel-neck caster kinematics.
  - **Manual Dial / Demo 3**: Test straight wide sweep vs 90° thin slice vs 45° diagonal directly on the floor (or via *Skip scan · Try Demo Floor*).
- **Themes & Export**: Switch between `Blue → Green`, `Blue → Clear`, and `Heatmap`, view a live 2D minimap, and share/save a PNG coverage summary card.

## Building & Sideloading the Unsigned IPA

GitHub Actions builds an unsigned Release `.ipa` on free `macos-26` runners on every push to `main` (and via manual *Run workflow*).

1. Open the **Actions** tab → latest **Build Unsigned IPA** run.
2. Download the `VacTraceAR-unsigned-ipa` artifact and unzip `VacTraceAR.ipa`.
3. Sign & install on your iPhone using **AltStore**, **SideStore**, **Sideloadly**, **Feather**, or **TrollStore**.

> Note: **LiDAR Auto** requires a Pro iPhone/iPad with a LiDAR scanner (iPhone 12 Pro or newer). **Aim Reticle**, **Wand Clip**, and **Manual Dial** work on any ARKit-capable iPhone running iOS 17+.

## Local Development (macOS / Xcode)

```bash
brew install xcodegen
xcodegen generate --spec project.yml
open VacTraceAR.xcodeproj
```
