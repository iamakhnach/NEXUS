import Foundation
import NEXUSKit

/// Фикстуры в формате настоящего Linux: деревья /proc, /sys, /etc и поддельные утилиты.
/// Два момента времени: t=0 и t=1 (через 2 секунды).
struct LinuxFixture {
    let root: URL
    var proc: String { root.appendingPathComponent("proc").path }
    var sys: String { root.appendingPathComponent("sys").path }
    var etc: String { root.appendingPathComponent("etc").path }
    var bin: String { root.appendingPathComponent("bin").path }

    private func write(_ rel: String, _ text: String, executable: Bool = false) throws {
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
    }

    init(step: Int, hasGPU: Bool = true, root: URL? = nil) throws {
        self.root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("nexus-fx-\(UUID().uuidString)")
        let t1 = step == 1

        try write("proc/uptime", t1 ? "1002.00 3804.00\n" : "1000.00 3800.00\n")
        try write("proc/stat", """
        cpu  \(t1 ? "1100 50 440 8240 110 0 30 0 0 0" : "1000 50 400 8000 100 0 20 0 0 0")
        cpu0 \(t1 ? "580 25 220 4090 60 0 10 0 0 0" : "500 25 200 4000 50 0 10 0 0 0")
        cpu1 \(t1 ? "520 25 220 4150 50 0 20 0 0 0" : "500 25 200 4000 50 0 10 0 0 0")
        intr 12345 1 2 3
        ctxt 999
        btime 1700000000

        """)
        try write("proc/meminfo", """
        MemTotal:       16384000 kB
        MemFree:         2048000 kB
        MemAvailable:    8192000 kB
        Buffers:          512000 kB
        Cached:          4096000 kB
        SwapCached:            0 kB
        Shmem:              1000 kB
        SReclaimable:     256000 kB
        SwapTotal:       2097152 kB
        SwapFree:        2000000 kB

        """)
        try write("proc/loadavg", "0.52 0.48 0.40 2/345 12345\n")
        try write("proc/net/dev", """
        Inter-|   Receive                                                |  Transmit
         face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
            lo: 1000 10 0 0 0 0 0 0 1000 10 0 0 0 0 0 0
          eth0: \(t1 ? "3000000" : "1000000") 1000 1 2 0 0 0 0 \(t1 ? "1500000" : "500000") 800 0 3 0 0 0 0
        docker0: \(t1 ? "400000" : "200000") 100 0 0 0 0 0 0 \(t1 ? "200000" : "100000") 80 0 0 0 0 0 0

        """)
        try write("proc/diskstats", """
           8       0 sda \(t1 ? "1100 0 28000 600 2200 0 48000 900" : "1000 0 20000 500 2000 0 40000 800") 0 900 1300
           8       1 sda1 \(t1 ? "1900 0 99000 400 2900 0 99000 700" : "900 0 19000 400 1900 0 39000 700") 0 800 1100
         259       0 nvme0n1 \(t1 ? "600 0 14000 110 700 0 16000 210" : "500 0 10000 100 600 0 12000 200") 0 250 300
         259       1 nvme0n1p1 \(t1 ? "999 0 99999 90 999 0 99999 190" : "400 0 9000 90 500 0 11000 190") 0 240 280
           7       0 loop0 \(t1 ? "999 0 99999 1 0 0 0 0" : "50 0 100 1 0 0 0 0") 0 1 1

        """)
        try write("proc/mounts", """
        /dev/sda1 / ext4 rw,relatime 0 0
        tmpfs /dev/shm tmpfs rw,nosuid,nodev 0 0
        /dev/sdb1 /mnt/data\\040disk xfs rw,relatime 0 0
        /dev/sda1 /var/lib/containers/bind ext4 rw,relatime 0 0

        """)
        try write("proc/net/tcp", """
          sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
           0: 0100007F:0035 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1 1 0000000000000000 100 0 0 10 0
           1: 0100007F:1F90 0100007F:C350 01 00000000:00000000 00:00000000 00000000     0        0 2 1 0000000000000000 100 0 0 10 0
           2: 0100007F:C350 0100007F:1F90 01 00000000:00000000 00:00000000 00000000     0        0 3 1 0000000000000000 100 0 0 10 0

        """)
        try write("proc/net/tcp6", """
          sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
           0: 00000000000000000000000000000000:0016 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 4 1 0000000000000000 100 0 0 10 0

        """)
        try write("proc/cpuinfo", (0..<8).map { i in
            "processor\t: \(i)\nvendor_id\t: GenuineIntel\nmodel name\t: Intel(R) Core(TM) i7-8700 CPU @ 3.20GHz\nphysical id\t: 0\nsiblings\t: 8\ncpu cores\t: 4\nbogomips\t: 6400\n\n"
        }.joined())

        try write("sys/class/thermal/thermal_zone0/type", "x86_pkg_temp\n")
        try write("sys/class/thermal/thermal_zone0/temp", "55000\n")
        try write("sys/class/thermal/thermal_zone1/type", "acpitz\n")
        try write("sys/class/thermal/thermal_zone1/temp", "27800\n")
        try write("sys/class/hwmon/hwmon0/name", "coretemp\n")
        try write("sys/class/hwmon/hwmon0/temp1_input", "57000\n")
        try write("sys/class/hwmon/hwmon0/temp1_label", "Package id 0\n")
        try write("sys/class/hwmon/hwmon0/temp2_input", "54000\n")
        try write("sys/class/hwmon/hwmon0/temp2_label", "Core 0\n")
        try write("sys/class/hwmon/hwmon1/name", "nvme\n")
        try write("sys/class/hwmon/hwmon1/temp1_input", "41850\n")
        try write("sys/class/hwmon/hwmon1/temp1_label", "Composite\n")
        try write("sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq", "3400000\n")
        try write("sys/devices/system/cpu/cpu1/cpufreq/scaling_cur_freq", "3600000\n")
        try write("sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq", "4200000\n")
        try write("sys/class/net/eth0/operstate", "up\n")
        try write("sys/class/net/eth0/address", "52:54:00:12:34:56\n")
        try write("sys/class/net/eth0/speed", "1000\n")
        try write("sys/class/net/eth0/mtu", "1500\n")
        try write("sys/class/net/lo/operstate", "unknown\n")
        try write("sys/class/net/lo/address", "00:00:00:00:00:00\n")
        try write("sys/class/net/lo/mtu", "65536\n")

        try write("etc/os-release", """
        PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"
        NAME="Debian GNU/Linux"
        VERSION_ID="12"
        ID=debian

        """)

        // Поддельные утилиты: на macOS нет nvidia-smi/lscpu/ip, а ps и df выводят другое.
        try write("bin/nvidia-smi", hasGPU ? """
        #!/bin/sh
        echo "0, NVIDIA GeForce RTX 3090, \(t1 ? 40 : 35), 2048, 24576, 61, 120.50, 350.00, 1695, 9751"
        echo "1, NVIDIA T4, 0, 0, 15360, [N/A], [Not Supported], 70.00, 585, 5001"
        exit 0

        """ : "#!/bin/sh\nexit 9\n", executable: true)
        try write("bin/ps", """
        #!/bin/sh
        case "$*" in
        *pcpu*sort*) ;;
        esac
        case "$*" in
        *--sort=-pcpu*)
          echo " 1234 root                     12.5  1.2 204800  86400 Ssl nginx"
          echo " 2345 www-data                  8.0  0.5  51200   3600 S   php-fpm: pool www"
          echo "    1 root                      0.1  0.0   9000 100000 Ss  systemd" ;;
        *--sort=-rss*)
          echo " 3456 postgres                  1.0 25.0 4096000    900 Ss  postgres"
          echo " 1234 root                     12.5  1.2 204800  86400 Ssl nginx" ;;
        esac

        """, executable: true)
        try write("bin/df", """
        #!/bin/sh
        echo "Filesystem     1024-blocks      Used Available Capacity Mounted on"
        echo "/dev/sda1        102400000  51200000  51200000      50% /"
        echo "tmpfs              8192000         0   8192000       0% /dev/shm"
        echo "/dev/sdb1        204800000  10240000 194560000       5% /mnt/data disk"
        echo "/dev/sda1        102400000  51200000  51200000      50% /var/lib/containers/bind"

        """, executable: true)
        try write("bin/ip", """
        #!/bin/sh
        echo "1: lo    inet 127.0.0.1/8 scope host lo\\       valid_lft forever preferred_lft forever"
        echo "2: eth0    inet 192.168.1.5/24 brd 192.168.1.255 scope global eth0\\       valid_lft forever preferred_lft forever"
        echo "2: eth0    inet6 fe80::5054:ff:fe12:3456/64 scope link \\       valid_lft forever preferred_lft forever"
        echo "2: eth0    inet6 2001:db8::5/64 scope global \\       valid_lft forever preferred_lft forever"

        """, executable: true)
        try write("bin/lscpu", """
        #!/bin/sh
        echo "Architecture:                    x86_64"
        echo "CPU(s):                          8"
        echo "Thread(s) per core:              2"
        echo "Core(s) per socket:              4"
        echo "Socket(s):                       1"
        echo "Model name:                      Intel(R) Core(TM) i7-8700 CPU @ 3.20GHz"

        """, executable: true)
        try write("bin/uname", """
        #!/bin/sh
        case "$1" in -s) echo Linux;; -r) echo 6.1.0-18-amd64;; -m) echo x86_64;; esac

        """, executable: true)
        try write("bin/hostname", "#!/bin/sh\necho logos\n", executable: true)
        try write("bin/id", "#!/bin/sh\necho 1000\n", executable: true)
    }

    func run(script: String, shell: String) async throws -> String {
        let env = [
            "PATH": "\(bin):/usr/bin:/bin:/usr/sbin:/sbin",
            "NEXUS_PROC": proc, "NEXUS_SYS": sys, "NEXUS_ETC": etc,
            // Нет /run/systemd/system на macOS — это нормально.
        ]
        let r = try await ProcessRunner.run(executable: shell, arguments: ["-c", script], environment: env, timeout: 20)
        return String(decoding: r.stdout, as: UTF8.self)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}
