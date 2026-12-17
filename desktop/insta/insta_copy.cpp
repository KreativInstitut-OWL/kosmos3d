// Small bridge to the Insta360 CameraSDK for insta.py. Own output lines start
// with '@', everything else is logging of the SDK. Built by build_insta.ps1.
//   insta_copy list            @camera <serial> <name>
//   insta_copy files <serial>  @file <path> ... @end, then for every stdin line
//                              "<path on camera>\t<local name>": @progress, @ok or @fail
#include <camera/camera.h>
#include <camera/device_discovery.h>

#include <chrono>
#include <iostream>
#include <memory>
#include <string>

static void say(const std::string& line) { std::cout << "\n@" << line << std::endl; }

int main(int argc, char** argv) {
    const std::string command = argc > 1 ? argv[1] : "";
    ins_camera::SetLogLevel(ins_camera::LogLevel::ERR);
    ins_camera::DeviceDiscovery discovery;
    auto devices = discovery.GetAvailableDevices();
    if (command == "list") {
        for (const auto& d : devices) say("camera\t" + d.serial_number + "\t" + d.camera_name);
        discovery.FreeDeviceDescriptors(devices);
        return 0;
    }
    if (command != "files" || argc < 3) return 2;

    std::shared_ptr<ins_camera::Camera> camera;
    for (const auto& d : devices)
        if (d.serial_number == argv[2]) camera = std::make_shared<ins_camera::Camera>(d.info);
    if (!camera || !camera->Open()) {
        say("error\tThe Insta360 does not answer");
        return 1;
    }
    discovery.FreeDeviceDescriptors(devices);
    for (const auto& path : camera->GetCameraFilesList()) say("file\t" + path);
    say("end");

    std::string line;
    while (std::getline(std::cin, line)) {
        const auto tab = line.find('\t');
        if (tab == std::string::npos) continue;
        auto last = std::chrono::steady_clock::time_point{};
        const bool ok = camera->DownloadCameraFile(
            line.substr(0, tab), line.substr(tab + 1), [&](int64_t done, int64_t total) {
                const auto now = std::chrono::steady_clock::now();
                if (now - last < std::chrono::milliseconds(300)) return;
                last = now;
                say("progress\t" + std::to_string(done) + "\t" + std::to_string(total));
            });
        say(ok ? "ok" : "fail");
    }
    camera->Close();
    return 0;
}
