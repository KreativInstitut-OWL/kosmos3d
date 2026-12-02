# Renders guide.html to ../KOSMOS3D-Guide.pdf (A4) with Microsoft Edge.
$edge = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
$html = (Resolve-Path "$PSScriptRoot\guide.html").Path
$pdf = Join-Path (Resolve-Path "$PSScriptRoot\..").Path 'KOSMOS3D-Guide.pdf'
& $edge --headless=new --disable-gpu --no-pdf-header-footer --virtual-time-budget=8000 "--print-to-pdf=$pdf" "file:///$($html.Replace([char]92,[char]47))"
