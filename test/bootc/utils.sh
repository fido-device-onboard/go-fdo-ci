#! /usr/bin/env bash

# Import util functions
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)/../rpm/utils.sh"

ssh_options=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)
ssh_key="id_rsa"
# Skip SSH key generation when BOOTC_SKIP_SSH_INIT is set (e.g., for Containerfile generation tests)
if [ -z "${BOOTC_SKIP_SSH_INIT:-}" ]; then
  sudo ssh-keygen -f id_rsa -N "" -q -t rsa-sha2-256 -b 2048 <<<y
  ssh_key_pub=$(cat "${ssh_key}.pub")
fi
manufacturer_ip="192.168.100.1"
rendezvous_ip="192.168.100.1"
owner_ip="192.168.100.1"

# Rebuild rv_info with bootc-specific IP addresses
rv_info="[{\"dns\": \"${rendezvous_dns}\", \"device_port\": \"${rendezvous_port}\", \"protocol\": \"${rendezvous_protocol}\", \"ip\": \"${rendezvous_ip}\", \"owner_port\": \"${rendezvous_port}\"}]"

bib_url="quay.io/centos-bootc/bootc-image-builder:latest"
services+=("firewalld" "libvirtd")

source /etc/os-release
log_info "Detected OS: ${ID} ${VERSION_ID}"
case "${ID}-${VERSION_ID}" in
  "fedora-44" | "fedora-45" | "fedora-46")
    # We can safely use rawhide OS variant for Fedora >= 44
    os_variant="fedora-rawhide"
    base_image_url="quay.io/fedora/fedora-bootc:${VERSION_ID}"
    boot_args="uefi"
    ;;
  "centos-9" | "centos-10")
    os_variant="centos-stream${VERSION_ID}"
    base_image_url="quay.io/centos-bootc/centos-bootc:stream${VERSION_ID}"
    boot_args="uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=no"
    ;;
  rhel-10*)
    os_variant="rhel10-unknown"
    base_image_url="${BOOTC_BASE_IMAGE:-registry.redhat.io/rhel10/rhel-bootc:${VERSION_ID}}"
    boot_args="uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=no"
    ;;
  *)
    log_error "Unsupported distro: ${ID}-${VERSION_ID}"
    exit 1
    ;;
esac

# Print Containerfile instructions to install go-fdo-client from brew.
containerfile_install_from_brew() {
  local brew_url="${1}"
  cat <<EOF
# --nogpgcheck and sslverify=false are intentional: internal brew servers
# use self-signed certificates and builds may not be GPG-signed.
RUN dnf install -y --nogpgcheck --setopt=sslverify=false $(rpms_from_brew_url "${brew_url}" | tr '\n' ' ')
EOF
}

# Print Containerfile instructions to install go-fdo-client from distro repos.
containerfile_install_from_distro() {
  cat <<EOF
RUN dnf install -y go-fdo-client
EOF
}

# Print Containerfile instructions to install go-fdo-client from a Copr repo.
containerfile_install_from_copr() {
  local copr="${1}"
  local rpms="${2}"
  local chroot
  chroot="$(copr_chroot_for_system)"
  cat <<EOF
RUN dnf=\$(readlink \$(command -v dnf)); [ "\${dnf}" = "dnf5" ] || dnf=dnf ; \\
    rpm -q --whatprovides \${dnf}'-command(copr)' &> /dev/null || \${dnf} install -y \${dnf}'-command(copr)'; \\
    \${dnf} copr enable -y '${copr}'${chroot:+ ${chroot}}; \\
    \${dnf} install -y ${rpms}; \\
    \${dnf} copr disable -y '${copr}'
EOF
}

# Print Containerfile instructions to install go-fdo-client from compose repos.
containerfile_install_from_compose() {
  local repo_base_name
  repo_base_name=$(generate_compose_repo_files files/compose)
  cat <<EOF
COPY files/compose/*.repo /etc/yum.repos.d/
RUN dnf install -y --disablerepo=* --enablerepo='${repo_base_name}*' go-fdo-client && \\
    rm -f /etc/yum.repos.d/${repo_base_name}*.repo
EOF
}

# Print Containerfile instructions to install go-fdo-client from source.
# Expects client RPMs to be already built and copied to files/client-rpms/.
containerfile_install_from_source() {
  cat <<EOF
COPY files/client-rpms/*.rpm /tmp/client-rpms/
RUN dnf install -y /tmp/client-rpms/*.rpm && \\
    rm -rf /tmp/client-rpms
EOF
}

# Print Containerfile instructions to install go-fdo-client according to
# the configured installation source (BREW_CLIENT_RPMS_URL, PACKIT_COPR_*,
# or CLIENT_INSTALLATION_SOURCE).
containerfile_client_install() {
  if [ -n "${BREW_CLIENT_RPMS_URL:-}" ]; then
    containerfile_install_from_brew "${BREW_CLIENT_RPMS_URL}"
  elif [ -v "PACKIT_COPR_RPMS" ] && [ -v "PACKIT_COPR_PROJECT" ]; then
    if [[ "${PACKIT_COPR_RPMS}" =~ go-fdo-client ]]; then
      # Install the specific NVRs from the PR Copr project
      containerfile_install_from_copr "${PACKIT_COPR_PROJECT}" "${PACKIT_COPR_RPMS}"
    else
      # Install from the default client Copr repo
      containerfile_install_from_copr "${client_copr_repo}" "${go_fdo_client_rpms}"
    fi
  else
    case "${client_installation_source}" in
    "distro")
      containerfile_install_from_distro
      ;;
    "copr")
      containerfile_install_from_copr "${client_copr_repo}" "${go_fdo_client_rpms}"
      ;;
    "compose")
      containerfile_install_from_compose
      ;;
    "source")
      containerfile_install_from_source
      ;;
    *)
      log_error "Unsupported client installation source: '${client_installation_source}'"
      ;;
    esac
  fi
}

build_bootc_container() {
  # Clean up files from previous runs
  rm -rf files

  # For source installation, build client RPMs on the host
  if [ -z "${BREW_CLIENT_RPMS_URL:-}" ] && \
     ! ([ -v "PACKIT_COPR_RPMS" ] && [ -v "PACKIT_COPR_PROJECT" ]) && \
     [ "${client_installation_source}" = "source" ]; then
    log_info "Building client RPMs from source on the host"
    fetch_client_repo
    pushd "${client_src_dir}" >/dev/null
    local client_rpms
    client_rpms=$(build_client_rpms)
    popd >/dev/null
    mkdir -p files/client-rpms
    # shellcheck disable=SC2086
    cp ${client_rpms} files/client-rpms/
  fi

  # For any RHEL host, generate a repo file pointing at the nightly compose so
  # that the built container image has enabled repos. This is unrelated to
  # installing go-fdo-client (which never needs repos, whichever path below is
  # taken) -- it's needed downstream by generate_iso_from_bootc(), since
  # bootc-image-builder depsolves additional packages (kernel, anaconda, etc.)
  # from repos baked into the image itself, and unregistered/unentitled RHEL
  # bootc base images otherwise ship with no enabled repos. The file is
  # generated at runtime (rather than kept as a static template) so it works
  # for any RHEL minor version (10.2, 10.3, ...) without code changes.
  local rhel_repo_file=""
  if [[ "${ID}" == "rhel" ]] && [ -n "${DOWNLOAD_NODE:-}" ]; then
    local major_ver="${VERSION_ID%%.*}"  # e.g. "10" from "10.2"
    rhel_repo_file="files/rhel-${VERSION_ID}.repo"
    mkdir -p files
    cat > "${rhel_repo_file}" << EOF
[RHEL-${VERSION_ID}-NIGHTLY-BaseOS]
name=baseos
baseurl=http://${DOWNLOAD_NODE}/rhel-${major_ver}/nightly/RHEL-${major_ver}/latest-RHEL-${VERSION_ID}/compose/BaseOS/\$basearch/os
enabled=1
# Nightly compose builds are not GPG-signed; gpgcheck=0 is intentional.
gpgcheck=0
sslverify=0
[RHEL-${VERSION_ID}-NIGHTLY-AppStream]
name=appstream
baseurl=http://${DOWNLOAD_NODE}/rhel-${major_ver}/nightly/RHEL-${major_ver}/latest-RHEL-${VERSION_ID}/compose/AppStream/\$basearch/os
enabled=1
# Nightly compose builds are not GPG-signed; gpgcheck=0 is intentional.
gpgcheck=0
sslverify=0
EOF
  fi

  # Build Containerfile
  tee Containerfile <<EOF
FROM ${base_image_url}
EOF

  # Copy RHEL repo file before client installation so distro/compose can use it
  if [ -n "${rhel_repo_file}" ]; then
    tee -a Containerfile <<EOF
COPY ${rhel_repo_file} /etc/yum.repos.d/rhel-${VERSION_ID}.repo
EOF
  fi

  # Add client installation instructions
  containerfile_client_install | tee -a Containerfile

  podman build --retry=5 --retry-delay=10s -t "fdo-bootc:latest" -f Containerfile .
}

generate_iso_from_bootc() {
  local -a repo_args=()

  # Use the client build's compose repos for the ISO installer packages.
  # files/compose exists only when the compose installation path was used.
  if [[ "${client_installation_source}" == "compose" &&
        -n "${COMPOSE_BASE_URL:-}" && -d files/compose ]]; then
    local repo_file repo_line
    for repo_file in files/compose/*.repo; do
      while IFS= read -r repo_line; do
        if [[ "${repo_line}" == baseurl=* ]]; then
          repo_args+=("--force-repo=${repo_line#baseurl=}")
        fi
      done < "${repo_file}"
    done
  fi

  rm -fr output
  mkdir -pv output
  sudo podman run \
    --rm \
    -it \
    --privileged \
    --pull=newer \
    --security-opt label=type:unconfined_t \
    -v "$(pwd)/output:/output" \
    -v "/var/lib/containers/storage:/var/lib/containers/storage" \
    "${bib_url}" \
    --type anaconda-iso \
    --rootfs xfs \
    --use-librepo=true \
    "${repo_args[@]}" \
    "localhost/fdo-bootc:latest"
}

generate_kickstart_iso() {
  if [[ ! -v "PACKIT_COPR_RPMS" ]]; then
    sudo dnf install -y lorax
  fi
  rm -fr /var/lib/libvirt/images/install.iso
  isomount=$(mktemp -d)
  sudo mount -v -o "ro" "output/bootiso/install.iso" "$isomount"
  new_ks_file="bib.ks"
  cat >"${new_ks_file}" <<EOFKS
text
$(cat "${isomount}/osbuild-base.ks")
$(cat "${isomount}/osbuild.ks")
EOFKS
  sed -i '/%include/d' "${new_ks_file}"
  sed -i '/%post --erroronfail/i\
user --name=admin --groups=wheel --homedir=/home/admin --iscrypted --password=\$6\$GRmb7S0p8vsYmXzH\$o0E020S.9JQGaHkszoog4ha4AQVs3sk8q0DvLjSMxoxHBKnB2FBXGQ/OkwZQfW/76ktHd0NX5nls2LPxPuUdl.' "${new_ks_file}"
  sed -i "/%post --erroronfail/i\
sshkey --username admin \"${ssh_key_pub}\"" "${new_ks_file}"
  sed -i "/bootc switch/a\
go-fdo-client --blob /boot/device_credential --debug device-init ${manufacturer_protocol}://${manufacturer_ip}:${manufacturer_port} --device-info=iot-device --key ec256" "${new_ks_file}"
  sed -i '/bootc switch/a\
echo "admin ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers.d/admin' "${new_ks_file}"
  log_info "==== New kickstart file ===="
  cat "${new_ks_file}"
  log_info "============================"
  log_info "Writing new ISO"
  sudo mkksiso -c "console=ttyS0,115200" --ks "$new_ks_file" "output/bootiso/install.iso" "/var/lib/libvirt/images/install.iso"
  sudo umount -v "$isomount"
  rm -rf "$isomount"
}

install_client() {
  # Install required packages
  if [[ ! -v "PACKIT_COPR_RPMS" ]]; then
    log_info "Install required packages"
    local packages=(podman jq gobject-introspection qemu-img qemu-kvm)

    # Add build dependencies for source installation
    if [ "${client_installation_source}" = "source" ]; then
      packages+=(git golang go-vendor-tools python3-tomlkit askalono-cli rpmdevtools go-rpm-macros)
    fi

    sudo dnf install -y "${packages[@]}"
  fi

  # Build container and generate ISO
  log_info "Building bootc container with go-fdo-client installed"
  build_bootc_container

  log_info "Using bootc image builder to generate anaconda-iso"
  generate_iso_from_bootc

  # Create modified kickstart file
  log_info "Generating kickstart file and mkksiso"
  generate_kickstart_iso
}

configure_service_firewalld() {
  # Install and configure firewall, required by libvirt
  if [[ ! -v "PACKIT_COPR_RPMS" ]]; then
    sudo dnf install -y firewalld
  fi
  sudo systemctl start firewalld

  # firewalld 2.4.1+ no longer blocks on D-Bus at startup; poll until ready
  # so the later libvirt network (zone=trusted) start doesn't race it.
  log_info "Waiting for firewalld D-Bus interface to be ready"
  local fw_timeout=30
  local fw_elapsed=0
  until sudo firewall-cmd --state >/dev/null 2>&1; do
    sleep 1
    fw_elapsed=$((fw_elapsed + 1))
    if ! systemctl is-active --quiet firewalld; then
      echo "firewalld systemd unit is not active" >&2
      sudo systemctl status firewalld --no-pager >&2 || true
      return 1
    fi
    if [[ ${fw_elapsed} -ge ${fw_timeout} ]]; then
      echo "firewalld did not become ready after ${fw_timeout} seconds" >&2
      return 1
    fi
  done
}

configure_service_libvirtd() {
  # Libvirt is required before go-fdo-server started as it provides IP address for go-fdo-server
  # Install and configure libvirt
  if [[ ! -v "PACKIT_COPR_RPMS" ]]; then
    log_info "Install required packages"
    local packages=(libvirt-client libvirt-daemon-kvm libvirt-daemon)
    sudo dnf install -y "${packages[@]}"
    [ "${ID}" != "centos" ] || sudo dnf install -y epel-release
  fi

  log_info "Configuring libvirt permissions"
  sudo tee /etc/polkit-1/rules.d/50-libvirt.rules >/dev/null <<'EOF'
polkit.addRule(function(action, subject) {
    if (action.id == "org.libvirt.unix.manage" &&
        subject.isInGroup("adm")) {
            return polkit.Result.YES;
    }
});
EOF

  log_info "Starting libvirt daemon"
  sudo systemctl start libvirtd
  if ! sudo virsh list --all >/dev/null; then
    echo "Failed to connect to libvirt" >&2
    exit 1
  fi

  # Setup libvirt network
  log_info "Setting up libvirt network"
  local network_xml="/tmp/integration.xml"
  sudo tee "${network_xml}" >/dev/null <<'EOF'
<network xmlns:dnsmasq='http://libvirt.org/schemas/network/dnsmasq/1.0'>
<name>integration</name>
<uuid>1c8fe98c-b53a-4ca4-bbdb-deb0f26b3579</uuid>
<forward mode='nat'>
  <nat>
    <port start='1024' end='65535'/>
  </nat>
</forward>
<bridge name='integration' zone='trusted' stp='on' delay='0'/>
<mac address='52:54:00:36:46:ef'/>
<ip address='192.168.100.1' netmask='255.255.255.0'>
  <dhcp>
    <range start='192.168.100.2' end='192.168.100.254'/>
    <host mac='34:49:22:B0:83:30' name='vm-1' ip='192.168.100.50'/>
    <host mac='34:49:22:B0:83:31' name='vm-2' ip='192.168.100.51'/>
    <host mac='34:49:22:B0:83:32' name='vm-3' ip='192.168.100.52'/>
  </dhcp>
</ip>
<dnsmasq:options>
  <dnsmasq:option value='dhcp-vendorclass=set:efi-http,HTTPClient:Arch:00016'/>
  <dnsmasq:option value='dhcp-option-force=tag:efi-http,60,HTTPClient'/>
  <dnsmasq:option value='dhcp-boot=tag:efi-http,&quot;http://192.168.100.1/httpboot/EFI/BOOT/BOOTX64.EFI&quot;'/>
</dnsmasq:options>
</network>
EOF

  # Define network if it doesn't exist
  if ! sudo virsh net-info integration >/dev/null 2>&1; then
    sudo virsh net-define "${network_xml}"
  fi

  # Start network if not active
  if [[ $(sudo virsh net-info integration | awk '/Active/ {print $2}') == "no" ]]; then
    sudo virsh net-start integration
  fi
}

run_device_initialization() {
  local guest_ip="192.168.100.50"
  if [[ ! -v "PACKIT_COPR_RPMS" ]]; then
    sudo dnf install -y virt-install
  fi
  sudo qemu-img create -f qcow2 "/var/lib/libvirt/images/disk.qcow2" 10G
  sudo restorecon -Rv /var/lib/libvirt/images/
  sudo virt-install --name="fdo-bootc" \
    --disk "path=/var/lib/libvirt/images/disk.qcow2,format=qcow2" \
    --ram 3072 \
    --vcpus 2 \
    --network "network=integration,mac=34:49:22:B0:83:30" \
    --os-type linux \
    --os-variant "${os_variant}" \
    --cdrom "/var/lib/libvirt/images/install.iso" \
    --boot "${boot_args}" \
    --nographics \
    --noautoconsole \
    --wait=-1 \
    --noreboot

  log_info "Starting VM..."
  sudo virsh start "fdo-bootc"

  # Wait for SSH
  if ! wait_for_ssh $guest_ip; then
    return 1
  fi

}

get_voucher_guid() {
  local guid=$(curl --fail --silent "${manufacturer_url}/api/v1/vouchers" | jq -r '.[0].guid')
  echo "${guid}"
}

run_fido_device_onboard() {
  local onboarded=1
  local guest_ip="192.168.100.50"
  log_info "Running FIDO Device Onboard"
  sudo ssh "${ssh_options[@]}" -i "${ssh_key}" "admin@${guest_ip}" \
    'set -o pipefail; sudo go-fdo-client --blob /boot/device_credential onboard --key ec256 --kex ECDH256 --debug | tee /tmp/onboarding.log'
  if sudo ssh "${ssh_options[@]}" -i "${ssh_key}" "admin@${guest_ip}" 'grep -q "FIDO Device Onboard Complete" /tmp/onboarding.log'; then
    onboarded=0
  fi
  return ${onboarded}
}

set_hostnames() {
  for service in "${services[@]}"; do
    service_ip=${service}_ip
    service_dns=${service}_dns
    if [[ -v "${service_ip}" ]] && [[ -v "${service_dns}" ]]; then
      log "  ⚙ ${!service_ip} ${!service_dns} "
      set_hostname "${!service_dns}" "${!service_ip}"
      log_success
    fi
  done
}

unset_hostnames() {
  log_info "Removing hostnames from '/etc/hosts'"
  for service in "${services[@]}"; do
    local service_ip=${service}_ip
    local service_dns=${service}_dns
    if [[ -v "${service_ip}" ]] && [[ -v "${service_dns}" ]]; then
      log "  ⚙ ${!service_ip} ${!service_dns} "
      unset_hostname "${!service_dns}" "${!service_ip}"
      log_success
    fi
  done
}

# Wait for SSH to be available
wait_for_ssh() {
  local ip_address=$1
  local max_attempts=30
  local attempt=0

  log_info "Waiting for SSH on ${ip_address}..."
  while [[ ${attempt} -lt ${max_attempts} ]]; do
    if ssh "${ssh_options[@]}" -i "${ssh_key}" "admin@${ip_address}" 'echo -n "READY"' 2>/dev/null | grep -q "READY"; then
      log_success "SSH is ready"
      return 0
    fi
    attempt=$((attempt + 1))
    sleep 10
  done

  log_error "SSH connection timed out after $((max_attempts * 10)) seconds"
  return 1
}

remove_files() {
  # Remove container generated during test
  sudo podman rmi fdo-bootc:latest
  # Destroy and delete virtual machine
  if [[ $(sudo virsh domstate "fdo-bootc") == "running" ]]; then
    sudo virsh destroy "fdo-bootc"
  fi
  sudo virsh undefine "fdo-bootc" --nvram
  # Delete disk files
  sudo rm -fr /var/lib/libvirt/images/disk.qcow2
  # Remove output files generated by bib
  sudo rm -fr output
  # Remove iso file
  sudo rm -fr "/var/lib/libvirt/images/install.iso"
}

cleanup() {
  [ ! -v "PACKIT_COPR_RPMS" ] || save_logs
  stop_services
  unset_hostnames
  uninstall_server
  remove_files
}
