const phase = process.argv[2] ?? 'full';
if (phase !== 'entry' && phase !== 'full') {
    throw new Error('Usage: node route.mjs [entry|full]');
}

const nodes = [
    { id: 'client', kind: 'client', label: 'MCP client', data: { icon: 'plug' } },
    { id: 'shim', kind: 'transport', label: 'stdio shim', data: { icon: 'terminal' } },
    { id: 'agent', kind: 'service', label: 'Background agent', data: { icon: 'server' } },
    { id: 'index', kind: 'read', label: 'Local search index', data: { icon: 'database' } },
    { id: 'policy', kind: 'write', label: 'Write policy', data: { icon: 'lock' } },
    { id: 'mail', kind: 'write', label: 'Mail and read-back', data: { icon: 'check' } },
];

const edges = [
    { id: 'stdio', from: 'client', to: 'shim', kind: 'stdio' },
    { id: 'xpc', from: 'shim', to: 'agent', kind: 'XPC' },
    { id: 'query', from: 'agent', to: 'index', kind: 'search' },
    { id: 'write', from: 'agent', to: 'policy', kind: 'authorize write' },
    { id: 'verify', from: 'policy', to: 'mail', kind: 'apply and verify' },
];

console.log(JSON.stringify({
    protocolVersion: 0,
    schema: 'graph/v0',
    entities: phase === 'entry' ? nodes.slice(0, 3) : nodes,
    relationships: phase === 'entry' ? edges.slice(0, 2) : edges,
}));
