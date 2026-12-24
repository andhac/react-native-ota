const path = require('path');
const { getDefaultConfig, mergeConfig } = require('@react-native/metro-config');

const repositoryRoot = path.resolve(__dirname, '..');
const defaults = getDefaultConfig(__dirname);

/**
 * `.claude/worktrees` holds complete copies of this repository, which Metro would otherwise take for
 * more packages of the same names. Only the folder directly under this root: an app that runs from
 * inside such a copy still sees its own files.
 */
const otherCopies = new RegExp(
  `^${path.join(repositoryRoot, '.claude', path.sep).replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}.*`,
);

/**
 * The library and the hoisted packages are outside this folder, so Metro watches the whole
 * repository. React and React Native resolve to the single hoisted copy.
 */
const config = {
  watchFolders: [repositoryRoot],
  resolver: {
    blockList: [defaults.resolver.blockList, otherCopies].flat(),
    nodeModulesPaths: [
      path.join(__dirname, 'node_modules'),
      path.join(repositoryRoot, 'node_modules'),
    ],
  },
};

module.exports = mergeConfig(defaults, config);
