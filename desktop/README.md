# KOSMOS 3D for Windows

Copies the GoPros without cables and turns a rig capture (Insta360 + GoPros) into a trained splat. Same look as the phone app.

## Copy the GoPros

The PC needs Bluetooth and Wi-Fi; keep it on a network cable if you want internet during the transfer.

1. Switch the cameras on and close the KOSMOS app on the phone (a camera talks to one Bluetooth device at a time).
2. **Cameras > Find cameras**.
3. First time only: on each camera open **Preferences > Wireless Connections > Connect Device** and leave that screen open, so it accepts this PC.
4. Enter the project, choose the period and press **Copy to PC**.

Files land in `<folder>\<project>\<camera>\`. Interrupted copies resume, files that are already there are skipped, and nothing is ever deleted from a camera.

**Insta360:** put its card into the PC or connect the camera by USB, then **Find cameras**. With the Insta360 SDK built in (see Development) USB control mode and the camera's Wi-Fi work too; join that Wi-Fi in Windows first.

## Process everything

Needs Spirula Studio with its SAM 3 model. Insta360 recordings (`.insv`) are copied like the GoPros or added by hand.

| Step | What happens |
| --- | --- |
| Pictures | 2 per second from videos, the sharpest of 3; photos are linked, not copied |
| Masks | SAM 3 cuts out people and gear; the black border of the Insta360 lenses is masked too |
| Camera positions | One reconstruction of all cameras. The order of capture is passed on, so rooms that look alike are not mixed up |
| Check | GoPro positions are compared with the Insta360 path. Wrong ones are left out; if the path itself jumps, the program asks before training |
| Training | Best: 40,000 steps, up to 20 million splats |

Everything is in `<project>\KOSMOS_dataset`. Stopped or restarted runs continue where they were. The program waits while another program uses the graphics card.

## Development

`pip install -r requirements.txt`, `python app.py`. Tests: `python -m unittest`. Build the exe: `.\build.ps1`.

Optional Insta360 SDK (apply at insta360.com, not part of this repository): `.\build_insta.ps1 -Sdk <unpacked CameraSDK>`. The result in `insta\bin` must not be published.
