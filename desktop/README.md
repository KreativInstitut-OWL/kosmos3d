# KOSMOS 3D Transfer (Windows)

Copies files from all GoPros to the PC without plugging them in. The PC needs Bluetooth and Wi-Fi; keep it on a network cable if you want internet during the transfer.

1. Switch the cameras on and close the KOSMOS app on the phone (a camera talks to one Bluetooth device at a time).
2. Start `KOSMOS3D-Transfer.exe` and choose **Find cameras**.
3. First time only: on each camera open **Preferences > Wireless Connections > Connect Device** and leave that screen open, so it accepts this PC.
4. Enter the project, choose the period and press **Copy to PC**.

For each camera the program reads the Wi-Fi name and password over Bluetooth, joins that Wi-Fi, copies the files, and moves on to the next one. Files land in `<folder>\<project>\<camera>\`, named `<project>_<camera>_<date>_<original>`. Interrupted copies resume, files that are already there are skipped, and nothing is ever deleted from a camera.

No camera in the list although they are on: switch Bluetooth off and on in the Windows settings, then search again.

From source: `pip install -r requirements.txt`, `python app.py`. Tests: `python -m unittest test_transfer`. Build the exe: `.\build.ps1`.
