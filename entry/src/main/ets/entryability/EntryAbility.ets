import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { LocalMailRepository } from '../data/LocalMailRepository';
import { BackgroundSyncScheduler } from '../service/BackgroundSyncScheduler';
import { ThunderbirdTheme } from '../theme/ThunderbirdTheme';
import { DeepLinkBroker } from '../service/DeepLinkBroker';
import { PushRegistrationService } from '../push/PushRegistrationService';
import { pushCommon, pushService } from '@kit.PushKit';

interface PushWantData {
  accountId?: string;
  uid?: string;
  provider?: string;
  eventId?: string;
}

const DOMAIN: number = 0x0000;

export default class EntryAbility extends UIAbility {
  private mainWindowStage?: window.WindowStage;
  private pendingExternalReturn: boolean = false;

  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    this.registerForegroundPushReceiver();
    this.pendingExternalReturn = this.captureExternalWant(want);
    hilog.info(DOMAIN, 'MailHelper', 'Application created');
  }

  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    if (!this.captureExternalWant(want)) return;
    this.pendingExternalReturn = true;
    this.presentMainWindow();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.mainWindowStage = windowStage;
    LocalMailRepository.shared().initialize(this.context).then(async () => {
      await this.applyPrivacyMode(windowStage);
      await this.applySystemBarStyle(windowStage);
      this.configureBackgroundSync();
      new PushRegistrationService().register();
      this.loadIndex(windowStage);
      if (this.pendingExternalReturn) {
        this.presentMainWindow();
      }
    }).catch((error: Error) => {
      hilog.error(DOMAIN, 'MailHelper', 'Failed to initialize database: %{public}s', error.message);
    });
  }

  onWindowStageDestroy(): void {
    this.mainWindowStage = undefined;
  }

  private captureExternalWant(want: Want): boolean {
    if (DeepLinkBroker.captureUri(want.uri ?? '')) return true;
    const accountId: string = this.wantParameter(want, 'accountId');
    const uid: string = this.wantParameter(want, 'uid');
    if (accountId.length > 0 && uid.length > 0) {
      DeepLinkBroker.capturePush(accountId, uid, this.wantParameter(want, 'provider'),
        this.wantParameter(want, 'eventId'));
      return true;
    }
    const data: string = this.wantParameter(want, 'data').length > 0 ?
      this.wantParameter(want, 'data') :
      (this.wantParameter(want, 'pushData').length > 0 ? this.wantParameter(want, 'pushData') :
        this.wantParameter(want, 'ohos.extra.param.key.pushData'));
    if (data.length > 0) {
      try {
        const payload: PushWantData = JSON.parse(data) as PushWantData;
        DeepLinkBroker.capturePush(payload.accountId ?? '', payload.uid ?? '',
          payload.provider ?? '', payload.eventId ?? '');
        return (payload.accountId ?? '').length > 0;
      } catch (_error) {
      }
    }
    return false;
  }

  private wantParameter(want: Want, name: string): string {
    const value: Object | undefined = want.parameters?.[name];
    return value === undefined || value === null ? '' : `${value}`;
  }

  private registerForegroundPushReceiver(): void {
    try {
      pushService.receiveMessage('DEFAULT', this, (payload: pushCommon.PushPayload) => {
        try {
          const data: PushWantData = JSON.parse(payload.data) as PushWantData;
          DeepLinkBroker.notifyIncomingMail(data.accountId ?? '', data.uid ?? '',
            data.provider ?? '', data.eventId ?? '');
        } catch (_error) {
          hilog.warn(DOMAIN, 'MailHelper', 'Ignored invalid foreground Push payload');
        }
      });
    } catch (_error) {
      hilog.warn(DOMAIN, 'MailHelper', 'Foreground Push receiver is unavailable on this device');
    }
  }

  private async presentMainWindow(): Promise<void> {
    if (!this.mainWindowStage) return;
    try {
      const mainWindow: window.Window = await this.mainWindowStage.getMainWindow();
      try {
        await mainWindow.restore();
      } catch (_error) {
      }
      await mainWindow.showWindow();
      this.pendingExternalReturn = false;
    } catch (_error) {
    }
  }

  private async configureBackgroundSync(): Promise<void> {
    const repository: LocalMailRepository = LocalMailRepository.shared();
    const enabled: boolean = (await repository.getSetting('background_sync', 'true')) === 'true';
    const wifiOnly: boolean = (await repository.getSetting('sync_wifi_only', 'false')) === 'true';
    const error: string = new BackgroundSyncScheduler().configure(enabled, wifiOnly);
    await repository.setSetting('background_scheduler_error', error);
  }

  private async applyPrivacyMode(windowStage: window.WindowStage): Promise<void> {
    try {
      const enabled: boolean =
        (await LocalMailRepository.shared().getSetting('protect_content', 'true')) === 'true';
      const mainWindow: window.Window = await windowStage.getMainWindow();
      await mainWindow.setWindowPrivacyMode(enabled);
    } catch (_error) {
    }
  }

  private async applySystemBarStyle(windowStage: window.WindowStage): Promise<void> {
    try {
      const mainWindow: window.Window = await windowStage.getMainWindow();
      // Keep the status bar visible, but remove the bottom navigation surface
      // and gesture indicator so edge-to-edge page content is not obscured.
      await mainWindow.setWindowSystemBarProperties({
        statusBarColor: ThunderbirdTheme.surface,
        statusBarContentColor: ThunderbirdTheme.onSurface,
        navigationBarColor: '#00FFFFFF',
        navigationBarContentColor: ThunderbirdTheme.outline
      });
      await mainWindow.setWindowSystemBarEnable(['status']);
      try {
        await mainWindow.setSpecificSystemBarEnabled('navigation', false, false);
        await mainWindow.setSpecificSystemBarEnabled('navigationIndicator', false, false);
      } catch (_error) {
      }
      await mainWindow.setWindowLayoutFullScreen(false);
    } catch (_error) {
    }
  }

  private loadIndex(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (error) => {
      if (error.code) {
        hilog.error(DOMAIN, 'MailHelper', 'Failed to load Index: %{public}s', JSON.stringify(error));
      }
    });
  }
}
