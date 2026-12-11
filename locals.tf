locals {
  # ip_plan.vm_ip_offset shifts the whole VM range inside the prefix, the same
  # way the controller's ipam shifts the K8sWorkerPool plan, so Terraform and the
  # controller agree on every address. The shift is applied to the range, not to
  # a negative offset: dvm = "-3" is counted from the end of the prefix and is
  # already absolute.
  vm_ip_offset   = tonumber(var.ip_plan.vm_ip_offset)
  m_node_abs     = tonumber(var.ip_plan.m_node) + local.vm_ip_offset
  w_node_abs     = tonumber(var.ip_plan.w_node) + local.vm_ip_offset
  dvm_abs        = tonumber(var.ip_plan.dvm) < 0 ? tonumber(var.ip_plan.dvm) : tonumber(var.ip_plan.dvm) + local.vm_ip_offset
  kubeapi_lb_abs = tonumber(var.ip_plan.kubeapi_lb) + local.vm_ip_offset
  ingress_lb_abs = tonumber(var.ip_plan.ingress_lb) + local.vm_ip_offset

  # Master nodes metadata
  master_nodes = [
    for i in range(tonumber(var.vms_config.masters.vm_count)) : {
      name = "${var.project.owner_org}-${var.project.name}-${var.project.env_name}-mst-${format("%02s", i + 1)}"
      ip   = cidrhost(var.os_config.vm_ip_cidr, i + local.m_node_abs)
    }
  ]

  # Worker nodes metadata
  worker_nodes = [
    for i in range(tonumber(var.vms_config.workers.vm_count)) : {
      name = "${var.project.owner_org}-${var.project.name}-${var.project.env_name}-wrk-${format("%02s", i + 1)}"
      ip   = cidrhost(var.os_config.vm_ip_cidr, i + local.w_node_abs)
    }
  ]

  # DVM host metadata
  dvm_ip   = cidrhost(var.os_config.vm_ip_cidr, local.dvm_abs)
  dvm_name = "${var.project.owner_org}-${var.project.name}-${var.project.env_name}-dvm"

  # vCloud API host entry
  vcloud_fqdn_entry = "${var.vcloud.server_ip}  ${split("/", var.vcloud.server_fqdn)[2]}"

  # NSX-T uses kube-vip for the KubeAPI and ingress VIPs; the Edge only performs NAT.
  use_kube_vip     = var.vcloud.network_type == "nsx-t"
  kubeapi_vip      = cidrhost(var.os_config.vm_ip_cidr, local.kubeapi_lb_abs)
  ingress_vip      = cidrhost(var.os_config.vm_ip_cidr, local.ingress_lb_abs)
  nsxt_rule_prefix = "${var.project.owner_org}-${var.project.name}-${var.project.env_name}"

  # Automatic Edge Gateway Public IP and External Network discovery.
  # NSX-T: public_ip is mandatory and lives in kubernetes.vip.public_ip (IP Spaces have no default external IP).
  # NSX-V: vcloud.public_ip is an optional override; otherwise it is auto-detected from the Edge Gateway.
  egw_public_ip = local.use_kube_vip ? var.kubernetes.vip.public_ip : (
    try(var.vcloud.public_ip, "") != "" ? var.vcloud.public_ip : data.vcd_edgegateway.egw[0].default_external_network_ip
  )

  egw_ext_net_name = local.use_kube_vip ? "" : (
    try(var.vcloud.external_network_name, "") != "" ? var.vcloud.external_network_name : coalesce(
      try([
        for net in data.vcd_edgegateway.egw[0].external_network : net.name
        if anytrue([for s in net.subnet : s.use_for_default_route])
      ][0], null),
      try(tolist(data.vcd_edgegateway.egw[0].external_network)[0].name, "")
    )
  )

  # SSH to the DVM: through the public DNAT port on NSX-T, directly to the internal IP otherwise
  dvm_ssh_cmd = local.use_kube_vip && var.kubernetes.vip.public_port_dvm_ssh != "" ? "ssh -p ${var.kubernetes.vip.public_port_dvm_ssh} ${var.os_config.vm_user_name}@${local.egw_public_ip}" : "ssh ${var.os_config.vm_user_name}@${local.dvm_ip}"

  # NSX-T DNAT rules: public port on kubernetes.vip.public_ip -> internal address and port
  nsxt_dnat_rules = merge(
    {
      kubeapi = {
        external_port = var.kubernetes.vip.public_port_kubeapi
        internal_ip   = local.kubeapi_vip
        internal_port = "6443"
      }
      ingress-http = {
        external_port = var.kubernetes.vip.public_port_ingress_http
        internal_ip   = local.ingress_vip
        internal_port = "80"
      }
    },
    var.kubernetes.vip.public_port_dvm_ssh == "" ? {} : {
      dvm-ssh = {
        external_port = var.kubernetes.vip.public_port_dvm_ssh
        internal_ip   = local.dvm_ip
        internal_port = "22"
      }
    }
  )

  # Additional API SANs: user-provided list plus the public Edge IP used for the public KubeAPI DNAT.
  k8s_api_extra_sans = distinct(concat(
    var.kubernetes.vip.k8s_api_extra_sans,
    local.egw_public_ip != "" ? [local.egw_public_ip] : []
  ))

  # Hosts file content
  hosts_content = join("\n", concat(
    [
      "      # vCloud API entry",
      "      ${local.vcloud_fqdn_entry}",
      "      # DVM host",
      "      ${local.dvm_ip}  ${local.dvm_name}",
      "      # Master nodes"
    ],
    [for node in local.master_nodes : "      ${node.ip}  ${node.name}"],
    [
      "      # Worker nodes"
    ],
    [for node in local.worker_nodes : "      ${node.ip}  ${node.name}"]
  ))

  # A worker's /etc/hosts. It carries the cluster's nodes under the name the
  # kubelet registers (lower case) and nothing else - the same set the
  # controller writes for the workers it creates. The DVM and the vCloud API
  # entry stay in hosts_content, which the DVM and the control plane use.
  worker_hosts_content = join("\n", concat(
    [
      "      # Master nodes"
    ],
    [for node in local.master_nodes : "      ${node.ip}  ${lower(node.name)}"],
    [
      "      # Worker nodes"
    ],
    [for node in local.worker_nodes : "      ${node.ip}  ${lower(node.name)}"]
  ))

  # Inventory file content for DVM (credentials use Ansible Vault placeholders)
  inventory_content = join("\n", [
    for line in split("\n", <<-EOT
[dvm]
${local.dvm_name}

[masters]
%{for node in local.master_nodes~}
${node.name} ansible_host=${node.ip}
%{endfor~}

[workers]
%{for node in local.worker_nodes~}
${node.name} ansible_host=${node.ip}
%{endfor~}

[k8s-nodes:children]
masters
workers

[k8s-nodes:vars]
ansible_connection=ssh
ansible_user="__VAULT_OS_ADMIN__"
ansible_ssh_pass="__VAULT_OS_PASSWORD__"
ansible_sudo_pass="__VAULT_OS_PASSWORD__"
ansible_ssh_common_args='-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null'

[dvm:vars]
ansible_connection=local
ansible_user="__VAULT_OS_ADMIN__"
ansible_sudo_pass="__VAULT_OS_PASSWORD__"
EOT
    ) : "      ${line}"
  ])

  # Target K8s version details from matrix
  target_version = lookup(var.versions, var.kubernetes.cluster.version)

  # Cluster variables content (YAML)
  cluster_vars_content = join("\n", [
    for line in split("\n", <<-EOT
---
# Kubernetes Cluster Identity
k8s_cluster_name: "${var.project.owner_org}-${var.project.name}-${var.project.env_name}"
k8s_cluster_id: "${var.project.owner_org}-${var.project.name}-${var.project.env_name}"
k8s_version: "${var.kubernetes.cluster.version}"
k8s_version_short: "${local.target_version.short}"
k8s_ver: "${local.target_version.full}"
k8s_full: "${local.target_version.full}"
k8s_containerd: "${local.target_version.containerd}"
# The pause image comes from the release matrix: the same value the containerd
# template and the K8sWorkerProfile render, so both paths run one sandbox.
k8s_containerd_sandbox_image: "${local.target_version.sandbox_image}"
k8s_cri_tools: "${local.target_version.cri_tools}"
helm_version: "${local.target_version.helm.helm_version}"
etcd_ver: "${local.target_version.etcd.etcd_ver}"
env_type: "${var.vcloud.env_type}"
docker_mirror: ""
k8s_controlPlane_Endpoint: "${local.kubeapi_vip}"

# Networking / CNI
k8s_service_subnet: "${var.kubernetes.cni.svc_subnet}"
k8s_pod_subnet: "${var.kubernetes.cni.pod_subnet}"
calico_network_cidr_blocksize: "${var.kubernetes.cni.calico_network_cidr_blocksize}"
calico_version: "${try(local.target_version.cni.calico_version, "v3.31.5")}"
tigera_version: "${try(local.target_version.cni.tigera_version, "v1.40.8")}"

# Storage / CSI
cloud_type: "vcloud"
vcloud_vdc: "${var.vcloud.vdc}"
vcloud_orgname: "${var.vcloud.orgname}"
vcloud_url: "${var.vcloud.server_fqdn}"
vcloud_ip: "${var.vcloud.server_ip}"
vcloud_csiadmin_username: "${var.vcloud.csi_svc}"
vcloud_csiadmin_password: "${var.vcloud.csi_svc_pwd}"
vcloud_catalogname: "${var.vcloud.catalogname}"
vcloud_vmtmplname: "${var.vcloud.vm_template_name}"
vcloud_orgvnet: "${var.vcloud.orgvnet_name}"
vapp_name: "${var.vcloud.vapp_name}"
sc_storage_policy_name: "${var.kubernetes.pvc.sc_storage_policy_name}"
sc_name: "${var.kubernetes.pvc.sc_name}"

# OS and System Configuration
os_admin_username: "${var.os_config.vm_user_name}"
vm_user_displayname: "${var.os_config.vm_user_displayname}"
vm_user_uid: ${var.os_config.vm_user_uid}
vm_user_gid: ${var.os_config.vm_user_gid}
os_nic1_name: "${var.os_config.os_nic1_name}"
def_dns: "${var.os_config.def_dns}"
env_dns1: "${var.os_config.env_dns1}"
env_dns2: "${var.os_config.env_dns2}"
env_dns3: "${try(var.os_config.env_dns3, "")}"

# Ingress Controller
ingress_controller_nodeport_http: "${var.kubernetes.ingress.controller_nodeport_http}"
ingress_controller_nodeport_https: "${var.kubernetes.ingress.controller_nodeport_https}"
ingress_ext_fqdn: "${var.kubernetes.ingress.ext_fqdn}"

# Observability / Monitoring
obs_type: "${var.obs_config.common.obs_type}"
vm_stack_type: "${try(var.obs_config.vm_stack.type, "operator")}"
remoteWriteUrl: "${try(var.obs_config.vm_stack.remoteWriteUrl, "")}"
remoteWriteUsername: "${try(var.obs_config.vm_stack.remoteWriteUsername, "")}"
remoteWritePassword: "${try(var.obs_config.vm_stack.remoteWritePassword, "")}"
label_env_name: "${try(var.obs_config.vm_stack.label_env_name, var.project.env_name)}"
label_project_name: "${try(var.obs_config.vm_stack.label_project_name, var.project.name)}"
env_name: "${try(var.obs_config.vm_stack.label_env_name, var.project.env_name)}"
project_name: "${try(var.obs_config.vm_stack.label_project_name, var.project.name)}"
k8s_type: "${try(var.obs_config.vm_stack.k8s_type, "vcloud")}"
dctr_name: "${try(var.obs_config.vm_stack.dctr_name, var.vcloud.vdc)}"

# Node Topology
masters_count: ${var.vms_config.masters.vm_count}
workers_count: ${var.vms_config.workers.vm_count}
master_pref: "${var.project.owner_org}-${var.project.name}-${var.project.env_name}-mst"
worker_pref: "${var.project.owner_org}-${var.project.name}-${var.project.env_name}-wrk"
master0_ip: "${local.master_nodes[0].ip}"
worker0_name: "${local.worker_nodes[0].name}"
%{if local.use_kube_vip~}

# kube-vip (NSX-T: no Edge load balancer, VIPs are announced via ARP from the masters)
kube_vip_enabled: ${var.kubernetes.vip.kube_vip_enabled}
kube_vip_version: "${var.kubernetes.vip.kube_vip_version}"
kube_vip_address: "${local.kubeapi_vip}"
ingress_lb_ip: "${local.ingress_vip}"
k8s_api_extra_sans: ${jsonencode(local.k8s_api_extra_sans)}
%{endif~}

# Optional: vcd-k8s-node-controller (consumed by the Ansible playbook)
node_controller_enabled: ${var.node_controller.enabled}
node_controller_acknowledge_terraform_ownership_loss: ${var.node_controller.acknowledge_terraform_ownership_loss}
node_controller_namespace: "${var.node_controller.namespace}"
node_controller_release_name: "${var.node_controller.release_name}"
node_controller_chart_repo: "${var.node_controller.chart_repo}"
node_controller_chart_name: "${var.node_controller.chart_name}"
node_controller_chart_version: "${var.node_controller.chart_version}"
node_controller_image_repository: "${var.node_controller.image_repository}"
node_controller_image_tag: "${var.node_controller.image_tag}"
node_controller_image_pull_policy: "${var.node_controller.image_pull_policy}"
node_controller_create_namespace: ${var.node_controller.create_namespace}
node_controller_create_vcd_secret: ${var.node_controller.create_vcd_secret}
node_controller_vcd_secret_name: "${var.node_controller.vcd_secret_name}"
# The same account the cluster is installed with: one credential, not two.
node_controller_vcd_user: "${var.vcloud.admin}"
node_controller_vcd_password: "${var.vcloud.admin_pwd}"
node_controller_vcd_insecure: ${var.node_controller.vcd_insecure}
node_controller_helm_timeout: "${var.node_controller.helm_timeout}"
node_controller_helm_atomic: ${var.node_controller.helm_atomic}
node_controller_replica_count: ${var.node_controller.replica_count}
node_controller_node_selector: ${jsonencode(var.node_controller.node_selector)}
node_controller_tolerations: ${jsonencode(var.node_controller.tolerations)}
node_controller_affinity: ${jsonencode(var.node_controller.affinity)}
node_controller_priority_class_name: "${var.node_controller.priority_class_name}"
node_controller_dns_policy: "${var.node_controller.dns_policy}"

# Management page (chart ui.*). The ingress is the cluster's, so the page is
# reachable on whatever name or IP the ingress controller answers on.
node_controller_bootstrap_ntp_servers: ${jsonencode(var.node_controller.bootstrap.ntp_servers)}
node_controller_bootstrap_apt_mirror: "${var.node_controller.bootstrap.apt_mirror != "" ? var.node_controller.bootstrap.apt_mirror : var.os_config.apt_mirror}"
node_controller_bootstrap_sysctls: ${jsonencode(var.node_controller.bootstrap.sysctls)}
node_controller_bootstrap_kernel_modules: ${jsonencode(var.node_controller.bootstrap.kernel_modules)}
# One release matrix: the pool's profile gets the same pause image as the
# Terraform-built nodes and their Ansible containerd template.
node_controller_bootstrap_containerd_sandbox_image: "${local.target_version.sandbox_image}"
node_controller_bootstrap_ca_bundle_file: "${var.node_controller.bootstrap.ca_bundle_file}"
node_controller_bootstrap_ssh_allowed_sources: ${jsonencode(var.node_controller.bootstrap.ssh_allowed_sources)}

node_controller_ui_enabled: ${var.node_controller.ui.enabled}
node_controller_ui_ingress_enabled: ${var.node_controller.ui.ingress_enabled}
node_controller_ui_auth_enabled: ${var.node_controller.ui.auth_enabled}
node_controller_ui_auth_secret_name: "${var.node_controller.ui.auth_secret_name}"
node_controller_ui_initial_passwords_secret_name: "${var.node_controller.ui.initial_passwords_secret_name}"
node_controller_ui_admin_username: "${var.node_controller.ui.admin_username}"
node_controller_ui_viewer_username: "${var.node_controller.ui.viewer_username}"

# K8sWorkerPool applied by stage_plays/11_create_node_controller_pool.yaml
node_controller_create_pool: ${var.node_controller.create_pool}
node_controller_pool_namespace: "default"
node_controller_pool_name: "${lower(join("-", [var.project.owner_org, var.project.name, var.project.env_name]))}"
node_controller_pool_token_ttl: "1h"
node_controller_pool_min_replicas: 1
node_controller_pool_cidr: "${var.os_config.vm_ip_cidr}"
# The pool carries the same plan, relative offsets plus the shift, so the
# controller reserves exactly the addresses Terraform used (ipPlan.vmIPOffset).
node_controller_pool_ip_vm_ip_offset: ${var.ip_plan.vm_ip_offset}
node_controller_pool_ip_m_node: ${var.ip_plan.m_node}
node_controller_pool_ip_w_node: ${var.ip_plan.w_node}
node_controller_pool_ip_dvm: ${var.ip_plan.dvm}
node_controller_pool_ip_kubeapi_lb: ${var.ip_plan.kubeapi_lb}
node_controller_pool_ip_ingress_lb: ${var.ip_plan.ingress_lb}
node_controller_pool_os_password_hash: "${var.os_config.vm_user_password}"
node_controller_pool_ssh_authorized_key: "${try(var.os_config.vm_user_ssh_key, "")}"
# The cluster's NTP sources, so a worker the controller creates keeps the same
# time as the nodes Terraform built (the pool carries them in
# spec.bootstrap.ntpServers).
node_controller_pool_ntp_servers: ${jsonencode(compact([var.os_config.ntp_srv1, var.os_config.ntp_srv2]))}
# The same AllowUsers list the cluster nodes write, so a worker the controller
# creates is reachable from the same networks as the nodes Terraform built.
node_controller_pool_ssh_allowed_sources: ${jsonencode(var.os_config.allowed_ssh_ips)}
node_controller_pool_worker_cpu: ${var.vms_config.workers.vm_cpu_count}
node_controller_pool_worker_ram: ${var.vms_config.workers.vm_ram_size}
node_controller_pool_worker_disk1_gb: ${var.disks_config.diskw1.sizegb}
node_controller_pool_worker_disk2_gb: ${var.disks_config.diskw2.sizegb}
# The controller clones a template, so it must grow the system disk itself;
# without this a controller-created worker has the template's 10 GB instead of
# the 20 GB the Terraform nodes get from override_template_disk.
node_controller_pool_worker_osdisk_gb: ${var.disks_config.osdisk.sizegb}
# NSX-V pool members point at the ingress controller NodePort, not at the
# virtual-server port.
node_controller_pool_ingress_port: ${var.kubernetes.ingress.controller_nodeport_http}
node_controller_pool_ingress_edge: "${var.vcloud.edgegw}"
node_controller_pool_catalog_org: "${var.vcloud.catalog_org}"
node_controller_pool_ingress_type: "${var.vcloud.network_type == "nsx-v" ? "nsxv" : "nsxt"}"
EOT
    ) : "      ${line}"
  ])

  # Rendered cloud-init files
  dns_servers_list = join(" ", compact([var.os_config.env_dns1, var.os_config.env_dns2, try(var.os_config.env_dns3, "")]))
  gateway_ip       = cidrhost(var.os_config.vm_ip_cidr, 1)
  cidr_prefix      = split("/", var.os_config.vm_ip_cidr)[1]
  dns_servers_json = jsonencode(compact([var.os_config.env_dns1, var.os_config.env_dns2, try(var.os_config.env_dns3, "")]))

  cloudinit_master_rendered = [
    for i, node in local.master_nodes : templatefile("${path.module}/templates/userdata_m.yaml", {
      vm_user_name        = var.os_config.vm_user_name
      vm_user_displayname = var.os_config.vm_user_displayname
      vm_user_uid         = var.os_config.vm_user_uid
      vm_user_gid         = var.os_config.vm_user_gid
      vm_user_password    = var.os_config.vm_user_password
      vm_user_ssh_key     = try(var.os_config.vm_user_ssh_key, "")
      hosts_content       = local.hosts_content
      dns_servers         = local.dns_servers_list
      os_nic1_name        = var.os_config.os_nic1_name
      node_ip             = node.ip
      cidr_prefix         = local.cidr_prefix
      gateway_ip          = local.gateway_ip
      dns_servers_json    = local.dns_servers_json
      ssh_ips             = var.os_config.allowed_ssh_ips
      apt_mirror          = var.os_config.apt_mirror
      ubuntu_animal_code  = var.os_config.ubuntu_animal_code
    })
  ]

  cloudinit_worker_rendered = [
    for i, node in local.worker_nodes : templatefile("${path.module}/templates/userdata_w.yaml", {
      vm_user_name        = var.os_config.vm_user_name
      vm_user_displayname = var.os_config.vm_user_displayname
      vm_user_uid         = var.os_config.vm_user_uid
      vm_user_gid         = var.os_config.vm_user_gid
      vm_user_password    = var.os_config.vm_user_password
      vm_user_ssh_key     = try(var.os_config.vm_user_ssh_key, "")
      hosts_content       = local.worker_hosts_content
      dns_servers         = local.dns_servers_list
      os_nic1_name        = var.os_config.os_nic1_name
      node_ip             = node.ip
      node_name           = lower(node.name)
      cidr_prefix         = local.cidr_prefix
      gateway_ip          = local.gateway_ip
      dns_servers_json    = local.dns_servers_json
      ssh_ips             = var.os_config.allowed_ssh_ips
      apt_mirror          = var.os_config.apt_mirror
      ubuntu_animal_code  = var.os_config.ubuntu_animal_code
    })
  ]

  # Cluster node IPs list for health-check / polling
  cluster_node_ips = join(" ", [for node in concat(local.master_nodes, local.worker_nodes) : node.ip])

  cloudinit_dvm_rendered = templatefile("${path.module}/templates/userdata_dvm.yaml", {
    vm_user_name         = var.os_config.vm_user_name
    vm_user_displayname  = var.os_config.vm_user_displayname
    vm_user_uid          = var.os_config.vm_user_uid
    vm_user_gid          = var.os_config.vm_user_gid
    vm_user_password     = var.os_config.vm_user_password
    vm_user_ssh_key      = try(var.os_config.vm_user_ssh_key, "")
    hosts_content        = local.hosts_content
    dns_servers          = local.dns_servers_list
    os_nic1_name         = var.os_config.os_nic1_name
    node_ip              = local.dvm_ip
    cidr_prefix          = local.cidr_prefix
    gateway_ip           = local.gateway_ip
    dns_servers_json     = local.dns_servers_json
    ssh_ips              = var.os_config.allowed_ssh_ips
    apt_mirror           = var.os_config.apt_mirror
    ubuntu_animal_code   = var.os_config.ubuntu_animal_code
    cluster_node_ips     = local.cluster_node_ips
    inventory_content    = local.inventory_content
    cluster_vars_content = local.cluster_vars_content
    ansible_repo_url     = var.ansible.git_repo.repo_url
    ansible_repo_name    = var.ansible.git_repo.repo_name
    ansible_repo_branch  = var.ansible.git_repo.repo_branch
    ansible_playbook     = var.ansible.git_repo.playbook_name
    os_admin_username    = var.os_config.vm_user_name
    ansible_ssh_pass     = var.os_config.ansible_ssh_pass
    vault_secret         = var.ansible.vault_secret
  })
}
