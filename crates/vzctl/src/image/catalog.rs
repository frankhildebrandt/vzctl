//! Pinned ARM64 cloud-image catalog: aliases, upstream resolvers, source
//! formats and checksum algorithms.

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum HashAlgorithm {
    Sha256,
    Sha512,
}

impl HashAlgorithm {
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::Sha256 => "sha256",
            Self::Sha512 => "sha512",
        }
    }

    pub(super) fn hex_len(self) -> usize {
        match self {
            Self::Sha256 => 64,
            Self::Sha512 => 128,
        }
    }
}

#[allow(dead_code)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum SourceFormat {
    Qcow2,
    Qcow2Xz,
    Raw,
    RawTarXz,
    RawZst,
    RawBz2,
    Ova,
    ZipQcow2,
}

impl SourceFormat {
    pub(super) fn label(self) -> &'static str {
        match self {
            Self::Qcow2 => "qcow2",
            Self::Qcow2Xz => "qcow2.xz",
            Self::Raw => "raw",
            Self::RawTarXz => "raw.tar.xz",
            Self::RawZst => "raw.zst",
            Self::RawBz2 => "raw.bz2",
            Self::Ova => "ova",
            Self::ZipQcow2 => "zip/qcow2",
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub(super) enum Checksum {
    Remote {
        url: &'static str,
        algorithm: HashAlgorithm,
    },
    Inline {
        algorithm: HashAlgorithm,
        digest: &'static str,
    },
}

#[derive(Clone, Copy, Debug)]
pub(super) enum Resolver {
    Static {
        url: &'static str,
        filename: &'static str,
        checksum: Checksum,
        format: SourceFormat,
    },
    FedoraCoreOs,
    Flatcar,
    GithubLatest {
        repository: &'static str,
        asset: &'static str,
        format: SourceFormat,
    },
    GithubTagged {
        repository: &'static str,
        tag: &'static str,
        asset: &'static str,
        sha256: &'static str,
        format: SourceFormat,
    },
}

#[derive(Clone, Copy, Debug)]
pub(super) struct CatalogEntry {
    pub(super) canonical: &'static str,
    pub(super) aliases: &'static [&'static str],
    pub(super) distribution: &'static str,
    pub(super) release: &'static str,
    /// Upstream image boots per VM without `image seal` (no machine-id or SSH
    /// host keys baked in) and runs cloud-init for the first-boot agent install.
    pub(super) clone_safe: bool,
    pub(super) resolver: Resolver,
}

pub(super) const CATALOG: &[CatalogEntry] = &[
    CatalogEntry {
        canonical: "ubuntu-latest",
        aliases: &["ubuntu-latest"],
        distribution: "Ubuntu",
        release: "26.04 LTS",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-arm64.img",
            filename: "ubuntu-26.04-server-cloudimg-arm64.img",
            checksum: Checksum::Remote {
                url: "https://cloud-images.ubuntu.com/releases/26.04/release/SHA256SUMS",
                algorithm: HashAlgorithm::Sha256,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "ubuntu-26.04",
        aliases: &["ubuntu-26.04"],
        distribution: "Ubuntu",
        release: "26.04 LTS",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-arm64.img",
            filename: "ubuntu-26.04-server-cloudimg-arm64.img",
            checksum: Checksum::Remote {
                url: "https://cloud-images.ubuntu.com/releases/26.04/release/SHA256SUMS",
                algorithm: HashAlgorithm::Sha256,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "ubuntu-24.04",
        aliases: &["ubuntu-24.04"],
        distribution: "Ubuntu",
        release: "24.04 LTS",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-arm64.img",
            filename: "ubuntu-24.04-server-cloudimg-arm64.img",
            checksum: Checksum::Remote {
                url: "https://cloud-images.ubuntu.com/releases/24.04/release/SHA256SUMS",
                algorithm: HashAlgorithm::Sha256,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "ubuntu-22.04",
        aliases: &["ubuntu-22.04"],
        distribution: "Ubuntu",
        release: "22.04 LTS",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://cloud-images.ubuntu.com/releases/22.04/release/ubuntu-22.04-server-cloudimg-arm64.img",
            filename: "ubuntu-22.04-server-cloudimg-arm64.img",
            checksum: Checksum::Remote {
                url: "https://cloud-images.ubuntu.com/releases/22.04/release/SHA256SUMS",
                algorithm: HashAlgorithm::Sha256,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "ubuntu-20.04",
        aliases: &["ubuntu-20.04"],
        distribution: "Ubuntu",
        release: "20.04 LTS",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://cloud-images.ubuntu.com/releases/20.04/release/ubuntu-20.04-server-cloudimg-arm64.img",
            filename: "ubuntu-20.04-server-cloudimg-arm64.img",
            checksum: Checksum::Remote {
                url: "https://cloud-images.ubuntu.com/releases/20.04/release/SHA256SUMS",
                algorithm: HashAlgorithm::Sha256,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "debian-latest",
        aliases: &["debian-latest"],
        distribution: "Debian",
        release: "13 (stable/Trixie)",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-arm64.qcow2",
            filename: "debian-13-generic-arm64.qcow2",
            checksum: Checksum::Remote {
                url: "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS",
                algorithm: HashAlgorithm::Sha512,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "debian-13",
        aliases: &["debian-13"],
        distribution: "Debian",
        release: "13 (Trixie)",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-arm64.qcow2",
            filename: "debian-13-generic-arm64.qcow2",
            checksum: Checksum::Remote {
                url: "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS",
                algorithm: HashAlgorithm::Sha512,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "debian-13-raw",
        aliases: &["debian-13-raw"],
        distribution: "Debian",
        release: "13 (Trixie, RAW)",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-arm64.tar.xz",
            filename: "debian-13-generic-arm64.tar.xz",
            checksum: Checksum::Remote {
                url: "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS",
                algorithm: HashAlgorithm::Sha512,
            },
            format: SourceFormat::RawTarXz,
        },
    },
    CatalogEntry {
        canonical: "debian-12",
        aliases: &["debian-12"],
        distribution: "Debian",
        release: "12 (Bookworm)",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-generic-arm64.qcow2",
            filename: "debian-12-generic-arm64.qcow2",
            checksum: Checksum::Remote {
                url: "https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS",
                algorithm: HashAlgorithm::Sha512,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "debian-11",
        aliases: &["debian-11"],
        distribution: "Debian",
        release: "11 (Bullseye)",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://cloud.debian.org/images/cloud/bullseye/latest/debian-11-generic-arm64.qcow2",
            filename: "debian-11-generic-arm64.qcow2",
            checksum: Checksum::Remote {
                url: "https://cloud.debian.org/images/cloud/bullseye/latest/SHA512SUMS",
                algorithm: HashAlgorithm::Sha512,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "alpine-latest",
        aliases: &["alpine-latest"],
        distribution: "Alpine Linux",
        release: "3.24.1",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/cloud/generic_alpine-3.24.1-aarch64-uefi-cloudinit-r0.qcow2",
            filename: "generic_alpine-3.24.1-aarch64-uefi-cloudinit-r0.qcow2",
            checksum: Checksum::Remote {
                url: "https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/cloud/generic_alpine-3.24.1-aarch64-uefi-cloudinit-r0.qcow2.sha512",
                algorithm: HashAlgorithm::Sha512,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "arch-latest",
        aliases: &["arch-latest"],
        distribution: "Arch Linux ARM",
        release: "rolling (UTM ARM64 VM snapshot)",
        clone_safe: false,
        resolver: Resolver::GithubTagged {
            repository: "utmapp/vm-downloads",
            tag: "archlinux-arm64",
            asset: "archlinux-arm64-utm4.zip",
            sha256: "e9891d07b5f1174cc5fc2a37dbb3844de5f9a2d3a5d3ee606891d9470196cfa8",
            format: SourceFormat::ZipQcow2,
        },
    },
    CatalogEntry {
        canonical: "fedora-latest",
        aliases: &["fedora-latest"],
        distribution: "Fedora Cloud",
        release: "44-1.7",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://download.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2",
            filename: "Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2",
            checksum: Checksum::Remote {
                url: "https://download.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/aarch64/images/Fedora-Cloud-44-1.7-aarch64-CHECKSUM",
                algorithm: HashAlgorithm::Sha256,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "rocky-latest",
        aliases: &["rocky-latest"],
        distribution: "Rocky Linux",
        release: "10.2",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://download.rockylinux.org/pub/rocky/10/images/aarch64/Rocky-10-GenericCloud-Base.latest.aarch64.qcow2",
            filename: "Rocky-10-GenericCloud-Base.latest.aarch64.qcow2",
            checksum: Checksum::Remote {
                url: "https://download.rockylinux.org/pub/rocky/10/images/aarch64/Rocky-10-GenericCloud-Base.latest.aarch64.qcow2.CHECKSUM",
                algorithm: HashAlgorithm::Sha256,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "alma-latest",
        aliases: &["alma-latest"],
        distribution: "AlmaLinux",
        release: "10 stable",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://repo.almalinux.org/almalinux/10/cloud/aarch64/images/AlmaLinux-10-GenericCloud-latest.aarch64.qcow2",
            filename: "AlmaLinux-10-GenericCloud-latest.aarch64.qcow2",
            checksum: Checksum::Remote {
                url: "https://repo.almalinux.org/almalinux/10/cloud/aarch64/images/CHECKSUM",
                algorithm: HashAlgorithm::Sha256,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "opensuse-latest",
        aliases: &["opensuse-latest"],
        distribution: "openSUSE Leap",
        release: "16.0",
        clone_safe: true,
        resolver: Resolver::Static {
            url: "https://download.opensuse.org/distribution/openSUSE-current/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2",
            filename: "Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2",
            checksum: Checksum::Remote {
                url: "https://download.opensuse.org/distribution/openSUSE-current/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2.sha256",
                algorithm: HashAlgorithm::Sha256,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "fedora-coreos-latest",
        aliases: &["fedora-coreos-latest", "coreos-latest"],
        distribution: "Fedora CoreOS",
        release: "stable stream",
        clone_safe: false,
        resolver: Resolver::FedoraCoreOs,
    },
    CatalogEntry {
        canonical: "flatcar-latest",
        aliases: &["flatcar-latest"],
        distribution: "Flatcar Container Linux",
        release: "stable channel",
        clone_safe: false,
        resolver: Resolver::Flatcar,
    },
    CatalogEntry {
        canonical: "photon-latest",
        aliases: &["photon-latest"],
        distribution: "VMware Photon OS",
        release: "5.0 GA",
        clone_safe: false,
        resolver: Resolver::Static {
            url: "https://packages.vmware.com/photon/5.0/GA/ova/photon-uefi-hw14-5.0-dde71ec57.aarch64.ova",
            filename: "photon-uefi-hw14-5.0-dde71ec57.aarch64.ova",
            checksum: Checksum::Inline {
                algorithm: HashAlgorithm::Sha512,
                digest: "ffecb532158fc2b0148e3fc2c7d54fcc743d6741fa4c733acf589cd6c493556630c08b4e601e65a5523db404f88ad1e8b4f6df0484a8a7a0de0889a99e6fea5a",
            },
            format: SourceFormat::Ova,
        },
    },
    CatalogEntry {
        canonical: "opensuse-microos-latest",
        aliases: &["opensuse-microos-latest"],
        distribution: "openSUSE MicroOS",
        release: "Tumbleweed current",
        clone_safe: false,
        resolver: Resolver::Static {
            url: "https://download.opensuse.org/ports/aarch64/tumbleweed/appliances/openSUSE-MicroOS.aarch64-ContainerHost-OpenStack-Cloud.qcow2",
            filename: "openSUSE-MicroOS.aarch64-ContainerHost-OpenStack-Cloud.qcow2",
            checksum: Checksum::Remote {
                url: "https://download.opensuse.org/ports/aarch64/tumbleweed/appliances/openSUSE-MicroOS.aarch64-ContainerHost-OpenStack-Cloud.qcow2.sha256",
                algorithm: HashAlgorithm::Sha256,
            },
            format: SourceFormat::Qcow2,
        },
    },
    CatalogEntry {
        canonical: "talos-latest",
        aliases: &["talos-latest"],
        distribution: "Talos Linux",
        release: "latest stable",
        clone_safe: false,
        resolver: Resolver::GithubLatest {
            repository: "siderolabs/talos",
            asset: "metal-arm64.raw.zst",
            format: SourceFormat::RawZst,
        },
    },
];

pub(super) fn catalog_entry(alias: &str) -> Option<&'static CatalogEntry> {
    CATALOG.iter().find(|entry| entry.aliases.contains(&alias))
}
