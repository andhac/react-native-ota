// CommonJS: the React Native CLI loads this synchronously, and the package is otherwise ESM.
// iOS needs no entry: the CLI finds the podspec at the package root, and rejects a path to it.
module.exports = {
  dependency: {
    platforms: {
      android: {
        sourceDir: './android',
        packageImportPath: 'import com.rnota.OtaPackage;',
        packageInstance: 'new OtaPackage()',
      },
    },
  },
};
