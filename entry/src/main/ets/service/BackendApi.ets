import { http } from '@kit.NetworkKit';
import { BackendConfig } from '../config/BackendConfig';
import { LocalMailRepository } from '../data/LocalMailRepository';
import { EmailProviderType } from '../model/MailModels';
import { describeError } from './ErrorFormatter';

const INSTALLATION_BEARER_KEY: string = 'backend_installation_bearer';

interface ErrorResponse {
  detail?: string;
}

interface InstallationResponse {
  installation_id: string;
  bearer_token?: string;
}

interface InstallationRegisterBody {
  push_token: string;
  registration_code: string;
}

interface OAuthStartBody {
  provider: EmailProviderType;
  email: string;
  client_account_id: string;
}

interface OAuthCompleteBody {
  grant: string;
}

interface NotificationPreferencesBody {
  notifications_enabled: boolean;
  quiet_hours_enabled: boolean;
  quiet_hours_start: number;
  quiet_hours_end: number;
  preview_mode: string;
}

interface OAuthStartResponse {
  authorization_url: string;
}

export interface BackendOAuthCompleteResponse {
  account_id: string;
  client_account_id: string;
  provider: EmailProviderType;
  email: string;
  access_token: string;
  expires_at: number;
}

interface BackendAccessTokenResponse {
  access_token: string;
  expires_at: number;
}

export class BackendApi {
  private repository: LocalMailRepository;

  constructor(repository: LocalMailRepository = LocalMailRepository.shared()) {
    this.repository = repository;
  }

  isEnabled(): boolean {
    return BackendConfig.isEnabled();
  }

  async registerPushToken(pushToken: string, registrationCode: string = ''): Promise<void> {
    if (!this.isEnabled() || pushToken.trim().length === 0) return;
    await this.registerInstallation(pushToken, registrationCode);
  }

  async registerDevice(registrationCode: string): Promise<void> {
    if (!this.isEnabled()) {
      throw new Error('实时推送服务地址尚未配置');
    }
    if (registrationCode.trim().length === 0) {
      throw new Error('请输入一次性设备注册码');
    }
    await this.registerInstallation('', registrationCode);
  }

  private async registerInstallation(pushToken: string, registrationCode: string = ''): Promise<void> {
    const bearer: string = await this.repository.readSecureSetting(INSTALLATION_BEARER_KEY);
    const body: InstallationRegisterBody = {
      push_token: pushToken,
      registration_code: registrationCode.trim().toUpperCase()
    };
    const response: InstallationResponse = await this.request<InstallationResponse>(
      '/v1/installations/register', http.RequestMethod.POST, body, bearer);
    if ((response.bearer_token ?? '').length > 0) {
      await this.repository.saveSecureSetting(INSTALLATION_BEARER_KEY, response.bearer_token ?? '');
    }
    await this.repository.setSetting('push_installation_id', response.installation_id);
    await this.repository.setSetting('push_last_registered_at', `${Date.now()}`);
    await this.repository.setSetting('push_last_error', '');
  }

  async startOAuth(provider: EmailProviderType, email: string, clientAccountId: string): Promise<string> {
    if ((await this.repository.readSecureSetting(INSTALLATION_BEARER_KEY)).length === 0) {
      throw new Error('设备尚未注册，请先在通知设置中输入一次性设备注册码');
    }
    const body: OAuthStartBody = { provider: provider, email: email, client_account_id: clientAccountId };
    const response: OAuthStartResponse = await this.authenticatedRequest<OAuthStartResponse>(
      '/v1/oauth/start', http.RequestMethod.POST, body);
    return response.authorization_url;
  }

  async completeOAuth(grant: string): Promise<BackendOAuthCompleteResponse> {
    const body: OAuthCompleteBody = { grant: grant };
    return this.authenticatedRequest<BackendOAuthCompleteResponse>(
      '/v1/oauth/complete', http.RequestMethod.POST, body);
  }

  async accessToken(backendAccountId: string): Promise<BackendAccessTokenResponse> {
    return this.authenticatedRequest<BackendAccessTokenResponse>(
      `/v1/accounts/${encodeURIComponent(backendAccountId)}/access-token`, http.RequestMethod.GET);
  }

  async removeAccount(backendAccountId: string): Promise<void> {
    await this.authenticatedRequest<Object>(
      `/v1/accounts/${encodeURIComponent(backendAccountId)}`, http.RequestMethod.DELETE);
  }

  async gmailRequest<T>(backendAccountId: string, path: string, method: http.RequestMethod,
    body?: Object): Promise<T> {
    if (backendAccountId.length === 0) throw new Error('Gmail 需要重新通过服务端授权');
    return this.authenticatedRequest<T>(
      `/v1/accounts/${encodeURIComponent(backendAccountId)}/gmail/${path}`, method, body, 120000);
  }

  async updateNotificationPreferences(enabled: boolean, quietHours: boolean): Promise<void> {
    if (!this.isEnabled()) return;
    const body: NotificationPreferencesBody = {
      notifications_enabled: enabled,
      quiet_hours_enabled: quietHours,
      quiet_hours_start: 22,
      quiet_hours_end: 8,
      preview_mode: 'sender_subject'
    };
    await this.authenticatedRequest<Object>(
      '/v1/installations/preferences', http.RequestMethod.PUT, body);
  }

  private async authenticatedRequest<T>(path: string, method: http.RequestMethod,
    body?: Object, readTimeout: number = 30000): Promise<T> {
    if (!this.isEnabled()) {
      throw new Error('实时推送服务地址尚未配置');
    }
    const bearer: string = await this.repository.readSecureSetting(INSTALLATION_BEARER_KEY);
    if (bearer.length === 0) {
      throw new Error('设备尚未完成 Push Kit 注册，请在真机联网启动应用后重试');
    }
    return this.request<T>(path, method, body, bearer, readTimeout);
  }

  private async request<T>(path: string, method: http.RequestMethod, body?: Object,
    bearer: string = '', readTimeout: number = 30000): Promise<T> {
    const request: http.HttpRequest = http.createHttp();
    const headers: Record<string, string> = { 'Accept': 'application/json' };
    if (body !== undefined) headers['Content-Type'] = 'application/json';
    if (bearer.length > 0) headers['Authorization'] = `Bearer ${bearer}`;
    try {
      const response: http.HttpResponse = await request.request(`${BackendConfig.baseUrl}${path}`, {
        method: method,
        header: headers,
        extraData: body === undefined ? undefined : JSON.stringify(body),
        expectDataType: http.HttpDataType.STRING,
        maxLimit: readTimeout > 30000 ? 100 * 1024 * 1024 : 5 * 1024 * 1024,
        connectTimeout: 15000,
        readTimeout: readTimeout
      });
      const responseText: string = typeof response.result === 'string' ? response.result : '';
      if (response.responseCode < 200 || response.responseCode >= 300) {
        let detail: string = `服务端返回 ${response.responseCode}`;
        try {
          const error: ErrorResponse = JSON.parse(responseText) as ErrorResponse;
          detail = error.detail ?? detail;
        } catch (_error) {
        }
        throw new Error(detail);
      }
      if (responseText.length === 0) return JSON.parse('{}') as T;
      return JSON.parse(responseText) as T;
    } catch (error) {
      throw new Error(`实时推送服务请求失败：${describeError(error)}`);
    } finally {
      request.destroy();
    }
  }
}
