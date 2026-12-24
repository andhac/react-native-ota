// CommonJS: the React Native CLI loads this synchronously, and the package is otherwise ESM.
module.exports = {
  dependency: {
    platforms: {
      android: {
        sourceDir: './android',
        packageImportPath: 'import com.rnota.OtaPackage;',
        packageInstance: 'new OtaPackage()',
      },
      ios: {
        podspecPath: './react-native-ota.podspec',
      },
    },
  },
};
