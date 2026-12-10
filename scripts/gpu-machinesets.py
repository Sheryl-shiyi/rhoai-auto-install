#!/usr/bin/env python3
"""Create the GPU MachineSets on AWS by cloning the installer's worker MachineSet.

Called by install.sh:  gpu-machinesets.py --replicas 0 --specs '[{"name": "gpu-l40s", ...}]'

Everything cluster-specific (AMI, subnet, security groups, IAM profile, tags) is already right in
the installer's worker MachineSet, so only the GPU parts change:
- a name of its own, <infraID>-<name>-<zone>, and a selector on that name. A clone that keeps the
  worker's `cluster-api-machineset` label selects the worker's machines too (maas-pulse T31).
- the instance type and a gp3 root volume of the given size (model images are tens of GB).
- the taint nvidia.com/gpu:NoSchedule in the template, so every new node is born with it.
- a `gpu-worker` node role label, and the given replica count (0 by default).
An existing MachineSet of that name is left alone, replicas included.
"""
import argparse
import copy
import json
import subprocess
import sys

NS = 'openshift-machine-api'
MS_LABEL = 'machine.openshift.io/cluster-api-machineset'
CLUSTER_LABEL = 'machine.openshift.io/cluster-api-cluster'


def oc(*args, stdin=None):
    r = subprocess.run(['oc', *args], input=stdin, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f'ERROR: oc {" ".join(args)}: {r.stderr.strip()}')
    return r.stdout


def source_machineset(items):
    """The installer's worker MachineSet: role worker, not one of ours, preferably running."""
    workers = [m for m in items
               if m['spec']['template']['metadata'].get('labels', {}).get('machine.openshift.io/cluster-api-machine-role') == 'worker'
               and 'gpu' not in m['metadata']['name']]
    if not workers:
        sys.exit('ERROR: no worker MachineSet to clone in openshift-machine-api')
    workers.sort(key=lambda m: -(m['spec'].get('replicas') or 0))
    return workers[0]


def clone(src, spec, replicas):
    infra = src['metadata']['labels'][CLUSTER_LABEL]
    provider = src['spec']['template']['spec']['providerSpec']['value']
    zone = provider.get('placement', {}).get('availabilityZone', 'zone')
    name = f"{infra}-{spec['name']}-{zone}"
    ms = {
        'apiVersion': src['apiVersion'],
        'kind': 'MachineSet',
        'metadata': {'name': name, 'namespace': NS, 'labels': {CLUSTER_LABEL: infra}},
        'spec': copy.deepcopy(src['spec']),
    }
    s = ms['spec']
    s['replicas'] = replicas
    s['selector'] = {'matchLabels': {CLUSTER_LABEL: infra, MS_LABEL: name}}
    s['template']['metadata']['labels'][MS_LABEL] = name
    t = s['template']['spec']
    p = t['providerSpec']['value']
    p['instanceType'] = spec['instanceType']
    for dev in p.get('blockDevices', []):
        if 'ebs' in dev:
            dev['ebs']['volumeSize'] = int(spec.get('volumeGiB', 250))
            dev['ebs']['volumeType'] = 'gp3'
    taints = [x for x in t.get('taints', []) if x.get('key') != 'nvidia.com/gpu']
    t['taints'] = taints + [{'key': 'nvidia.com/gpu', 'effect': 'NoSchedule'}]
    t.setdefault('metadata', {}).setdefault('labels', {})['node-role.kubernetes.io/gpu-worker'] = ''
    return name, ms


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--replicas', type=int, default=0)
    ap.add_argument('--specs', required=True, help='JSON list of {name, instanceType, volumeGiB}')
    a = ap.parse_args()
    items = json.loads(oc('get', 'machinesets.machine.openshift.io', '-n', NS, '-o', 'json'))['items']
    existing = {m['metadata']['name']: m for m in items}
    src = source_machineset(items)
    print(f"    cloning {src['metadata']['name']}")
    for spec in json.loads(a.specs):
        name, ms = clone(src, spec, a.replicas)
        if name in existing:
            print(f"    GPU MachineSet {name} exists (replicas {existing[name]['spec'].get('replicas')}): kept")
            continue
        oc('create', '-f', '-', stdin=json.dumps(ms))
        print(f"    GPU MachineSet {name} created: {spec['instanceType']}, {spec.get('volumeGiB', 250)} GiB gp3, "
              f"taint nvidia.com/gpu:NoSchedule, replicas {a.replicas}")


if __name__ == '__main__':
    main()
