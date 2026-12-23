import { pushService } from '@kit.PushKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LocalMailRepository } from '../data/LocalMailRepository';
import { BackendApi } from '../service/BackendApi';
import { describeError } from '../service/ErrorFormatter';

const DOMAIN: number = 0x0000;
const TAG: string = 'MailHelperPush';
const PUSH_CLIENT_ID: string = '2037152627963199488';
const PUSH_CLIENT_ID_SETTING: string = 'push_client_id';

export class PushRegistrationService {
  private repository: LocalMailRepository;

  constructor(repository: LocalMailRepository = LocalMailRepository.shared()) {
    this.repository = repository;
  }

  async register(): Promise<void> {
    await this.registerInternal('', false);
  }

  async registerWithCode(registrationCode: string): Promise<void> {
    const backend: BackendApi = new BackendApi(this.repository);
    await backend.registerDevice(registrationCode.trim());
    // Device enrollment does not depend on Push Kit availability (for example,
    // on an emulator). Once enrolled, try to attach the real push token.
    await this.registerInternal('', false);
  }

  private async registerInternal(registrationCode: string, propagateError: boolean): Promise<void> {
    const backend: BackendApi = new BackendApi(this.repository);
    if (!backend.isEnabled()) return;
    try {
      const registeredClientId: string =
        await this.repository.getSetting(PUSH_CLIENT_ID_SETTING, '');
      if (registeredClientId !== PUSH_CLIENT_ID) {
        try {
          await pushService.deleteToken();
          hilog.info(DOMAIN, TAG, 'Cleared cached Push token after client identity change');
        } catch (_error) {
        }
      }
      const pushToken: string = await pushService.getToken();
      await backend.registerPushToken(pushToken, registrationCode);
      await this.repository.setSetting(PUSH_CLIENT_ID_SETTING, PUSH_CLIENT_ID);
      hilog.info(DOMAIN, TAG, 'Push token registered successfully, length=%{public}d', pushToken.length);
      const notificationsEnabled: boolean =
        (await this.repository.getSetting('notifications_enabled', 'true')) === 'true';
      const quietHours: boolean =
        (await this.repository.getSetting('notifications_quiet_hours', 'false')) === 'true';
      await backend.updateNotificationPreferences(notificationsEnabled, quietHours);
    } catch (error) {
      const businessError: BusinessError = error as BusinessError;
      const detail: string = describeError(error);
      hilog.error(DOMAIN, TAG, 'Push registration failed: code=%{public}d message=%{public}s',
        businessError.code ?? -1, detail);
      await this.repository.setSetting('push_last_error', detail).catch(() => {});
      if (propagateError) {
        throw new Error(detail);
      }
    }
  }
}
