import backendConfig from './backend-config.json';

interface BackendConfigFile {
  baseUrl: string;
}

const CONFIG: BackendConfigFile = backendConfig as BackendConfigFile;

export class BackendConfig {
  static readonly baseUrl: string = CONFIG.baseUrl.trim().replace(/\/$/g, '');

  static isEnabled(): boolean {
    return BackendConfig.baseUrl.startsWith('https://') ||
      BackendConfig.baseUrl.startsWith('http://127.0.0.1') ||
      BackendConfig.baseUrl.startsWith('http://localhost');
  }
}

