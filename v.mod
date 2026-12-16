Module {
	name: 'app'
	description: 'Explicit-policy V application layer: composition root and lifecycle with reverse cleanup and liveness/readiness health probes, pure-reducer UI model/layout/accessibility/window adapter, CLI/TUI with Unicode-width tables and diff screens, bounded media frames/resampling/codec lifecycle, generational SoA archetype ECS and system scheduler, bounded layout-aware document parsing and chunking, and fail-closed versioned sandboxed plugin host'
	version: '0.4.0'
	license: 'MIT'
	author: 'Lukasz Radkiewicz'
	repo_url: 'https://github.com/radoxv/app'
	repo_branch: 'main'
	dependencies: [
		'https://github.com/radoxv/base',
		'https://github.com/radoxv/memory',
		'https://github.com/radoxv/kernels',
		'https://github.com/radoxv/codec',
		'https://github.com/radoxv/collections',
		'https://github.com/radoxv/flow',
		'https://github.com/radoxv/observe',
		'https://github.com/radoxv/search',
		'https://github.com/radoxv/state',
		'https://github.com/radoxv/inspect',
		'https://github.com/radoxv/security',
	]
}
