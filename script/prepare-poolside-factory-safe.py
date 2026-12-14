#!/usr/bin/env python3
"""Build Safe authorization batch and deployment manifest from a completed PoolsideFactory broadcast.

Uses only Python's standard library and cast. Never predicts addresses and never signs or submits transactions.
"""
import argparse
import datetime
import json
import os
from pathlib import Path
import subprocess
import time
import urllib.request

SAFE = '0x45B220860A39f717Dc7daFF4fc08B69CB89d1cc9'
UTILS = '0x82e55aad6920e3fb97441772a4d3a22e332d6137'
VAULT = '0x4a315e98d87c049b92e31a677a4dec63f4ef8f7f'
MANAGER = '0xef1367c2b487233315fe14909a738c7517a41bed'
AUTOMATION = '0x3ec2e05000c0cf305ab5664391f888e92f12a23a'
AUTO_EXIT = '0x14af659621ea6b882b966ce07010dada722309cf'
NPM = '0x4857db576ee0e45f10525ec59527bfd10beec60b'
PREVIOUS_FACTORY = '0xa0389a0943e602832f1c2b8a33a3c5672eef5ea6'


def calldata(signature, *args):
    return subprocess.check_output(['cast', 'calldata', signature, *map(str, args)], text=True).strip()


def git_commit(repo_root):
    return subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo_root, text=True).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('broadcast', type=Path, help='Completed broadcast/DeployPoolsideFactory.s.sol/8453/run-latest.json')
    parser.add_argument('--out', type=Path, required=True, help='Output directory for Safe batch and deployment manifest')
    args = parser.parse_args()

    rpc_url = os.environ.get('BASE_RPC_URL')
    if not rpc_url and os.environ.get('ALCHEMY_API_KEY'):
        rpc_url = f"https://base-mainnet.g.alchemy.com/v2/{os.environ['ALCHEMY_API_KEY']}"
    if not rpc_url:
        raise SystemExit('Set BASE_RPC_URL or ALCHEMY_API_KEY before running.')

    def rpc(method, params):
        req = urllib.request.Request(
            rpc_url,
            json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}).encode(),
            {'Content-Type': 'application/json'},
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as response:
                result = json.load(response)
        except Exception:
            raise SystemExit('RPC request failed; check Base RPC access. No output generated.') from None
        if 'error' in result:
            raise SystemExit(f"RPC returned an error: {result['error']}. No output generated.")
        return result['result']

    if int(rpc('eth_chainId', []), 16) != 8453:
        raise SystemExit('Expected Base chain 8453.')

    block = rpc('eth_blockNumber', [])
    block_num = int(block, 16)

    def read(address, signature, *call_args):
        return rpc('eth_call', [{'to': address, 'data': calldata(signature, *call_args)}, block])

    def address_word(raw):
        return '0x' + raw[-40:]

    def require_address(address, signature, expected, *call_args):
        actual = address_word(read(address, signature, *call_args))
        if actual.lower() != expected.lower():
            raise SystemExit(f'Unexpected {signature} on {address}: got {actual}, expected {expected}.')

    def require_bool(address, signature, expected, *call_args):
        actual = int(read(address, signature, *call_args), 16) != 0
        if actual != expected:
            raise SystemExit(f'Unexpected {signature} on {address}: got {actual}, expected {expected}.')

    record = json.loads(args.broadcast.read_text())
    txs = record.get('transactions', [])
    if not txs:
        raise SystemExit('Broadcast contains no transactions.')

    creations = {}
    for tx in txs:
        if not tx.get('hash'):
            raise SystemExit('Missing transaction hash: this is not a completed broadcast.')
        receipt = rpc('eth_getTransactionReceipt', [tx['hash']])
        if receipt is None or int(receipt['status'], 16) != 1:
            raise SystemExit(f"Pending or failed transaction {tx['hash']}. Resolve before generating Safe batch.")
        if tx.get('transactionType') in ('CREATE', 'CREATE2'):
            name = tx.get('contractName')
            if name not in ('PoolsideFactory', 'PoolsidePositionDeployer'):
                raise SystemExit(f'Unexpected contract creation in broadcast: {name}.')
            if name in creations:
                raise SystemExit(f'Ambiguous broadcast: multiple {name} creations.')
            if tx.get('transactionType') == 'CREATE2':
                # CREATE2 goes through the deterministic deployer proxy, so receipt.contractAddress is null.
                addr = tx.get('contractAddress')
                if not addr:
                    raise SystemExit(f'Missing CREATE2 contractAddress for {name}.')
            else:
                addr = receipt.get('contractAddress')
                if not addr or addr.lower() != tx['contractAddress'].lower():
                    raise SystemExit(f'Deployment address mismatch for {name}.')
            dep_block = int(receipt['blockNumber'], 16)
            if dep_block > block_num:
                raise SystemExit('Deployment is newer than validation block; rerun.')
            creations[name] = {
                'contract': name,
                'address': addr.lower(),
                'transaction': tx['hash'].lower(),
                'deploymentBlock': dep_block,
                'explorer': f'https://basescan.org/address/{addr}#code',
            }

    if 'PoolsideFactory' not in creations:
        raise SystemExit('Broadcast does not contain a PoolsideFactory creation.')

    factory_addr = creations['PoolsideFactory']['address']
    for item in creations.values():
        if rpc('eth_getCode', [item['address'], block]) == '0x':
            raise SystemExit(f"Missing deployed bytecode for {item['contract']} at {item['address']}.")

    # Verify all live immutable bindings on the newly deployed PoolsideFactory.
    require_address(factory_addr, 'utils()', UTILS)
    require_address(factory_addr, 'vault()', VAULT)
    require_address(factory_addr, 'manager()', MANAGER)
    require_address(factory_addr, 'automation()', AUTOMATION)
    require_address(factory_addr, 'autoExit()', AUTO_EXIT)
    require_address(factory_addr, 'npm()', NPM)

    # Verify shared suite invariants and existing-factory continuity.
    require_bool(UTILS, 'vaults(address)', True, VAULT)
    require_address(AUTO_EXIT, 'owner()', SAFE)
    require_bool(AUTO_EXIT, 'operators(address)', True, PREVIOUS_FACTORY)

    already_authorized = int(read(AUTO_EXIT, 'operators(address)', factory_addr), 16) != 0
    if int(read(AUTOMATION, 'simpleRewardX64()'), 16) != (1 << 64) // 10:
        raise SystemExit('AutoRangeAndCompound simpleRewardX64 is not 10%.')

    safe_tx = {
        'to': AUTO_EXIT,
        'value': '0',
        'data': calldata('setOperator(address,bool)', factory_addr, 'true'),
        'contractMethod': {
            'inputs': [
                {'internalType': 'address', 'name': 'operator', 'type': 'address'},
                {'internalType': 'bool', 'name': 'active', 'type': 'bool'},
            ],
            'name': 'setOperator',
            'payable': False,
        },
        'contractInputsValues': {
            'operator': factory_addr,
            'active': 'true',
        },
    }
    safe_batch = {
        'version': '1.0',
        'chainId': '8453',
        'createdAt': int(time.time() * 1000),
        'meta': {
            'name': 'Poolside: authorize new PoolsideFactory on AutoExit',
            'description': (
                f'Authorize replacement PoolsideFactory ({factory_addr}) bound to custody-fixed '
                f'Base Aero V3Utils ({UTILS}) as an operator on AutoExit ({AUTO_EXIT}). '
                f'Preserves previous PoolsideFactory ({PREVIOUS_FACTORY}) authorization for existing holders.'
            ),
            'txBuilderVersion': '1.18.0',
            'createdFromSafeAddress': SAFE,
        },
        'transactions': [safe_tx],
    }

    repo_root = Path(__file__).resolve().parents[1]
    manifest = {
        'chainId': 8453,
        'deployedOn': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%d'),
        'protocolSourceCommit': git_commit(repo_root),
        'configurationCheckedAtBlock': block_num,
        'scope': 'Poolside only (replacement PoolsideFactory bound to custody-fixed Base Aero V3Utils); not a Revert app transaction target',
        'sharedProtocolManifest': 'base-aero-2026-11-05.json',
        'v3UtilsManifest': 'base-aero-2026-11-26.json',
        'contracts': [creations[name] for name in ('PoolsidePositionDeployer', 'PoolsideFactory') if name in creations],
        'bindings': {
            'utils': UTILS,
            'vault': VAULT,
            'manager': MANAGER,
            'automation': AUTOMATION,
            'autoExit': AUTO_EXIT,
            'npm': NPM,
        },
        'autoExitAuthorization': {
            'safe': SAFE.lower(),
            'authorizedAtCheckedBlock': already_authorized,
            'safeBatchFile': 'safe-authorize-poolside-factory.json',
        },
        'previousFactory': {
            'address': PREVIOUS_FACTORY,
            'utils': '0x2d26e210746e3e395827adb20caafe496bdae537',
            'autoExitAuthorizationPreservedAtCheckedBlock': True,
            'retainedForExistingPositions': True,
        },
    }

    args.out.mkdir(parents=True, exist_ok=True)
    safe_path = args.out / 'safe-authorize-poolside-factory.json'
    manifest_path = args.out / 'base-poolside-factory.json'
    safe_path.write_text(json.dumps(safe_batch, indent=2) + '\n')
    manifest_path.write_text(json.dumps(manifest, indent=2) + '\n')
    print(f'Validated PoolsideFactory {factory_addr} at Base block {block_num}.')
    print(f'Wrote Safe batch: {safe_path}')
    print(f'Wrote manifest:   {manifest_path}')
    if already_authorized:
        print('Note: factory is ALREADY authorized on AutoExit.')
    else:
        print(f'Next step: import {safe_path} into Base Safe {SAFE} and execute AutoExit.setOperator({factory_addr}, true).')


if __name__ == '__main__':
    main()
