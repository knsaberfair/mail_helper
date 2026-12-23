export class PushNavigationTarget {
  accountId: string;
  uid: number;
  provider: string;
  eventId: string;

  constructor(accountId: string, uid: number, provider: string = '', eventId: string = '') {
    this.accountId = accountId;
    this.uid = uid;
    this.provider = provider;
    this.eventId = eventId;
  }
}

type OAuthGrantResolver = (grant: string) => void;
type OAuthErrorResolver = (error: Error) => void;
export type IncomingMailListener = (target: PushNavigationTarget) => void;

export class DeepLinkBroker {
  private static oauthGrant: string = '';
  private static oauthError: string = '';
  private static grantResolver?: OAuthGrantResolver;
  private static errorResolver?: OAuthErrorResolver;
  private static pushTarget?: PushNavigationTarget;
  private static incomingMailListeners: IncomingMailListener[] = [];

  static captureUri(uri: string): boolean {
    if (uri.startsWith('mailhelper://oauth/complete')) {
      const grant: string = DeepLinkBroker.queryValue(uri, 'grant');
      const error: string = DeepLinkBroker.queryValue(uri, 'error');
      if (grant.length > 0) {
        DeepLinkBroker.oauthGrant = grant;
        if (DeepLinkBroker.grantResolver) DeepLinkBroker.grantResolver(grant);
      } else if (error.length > 0) {
        DeepLinkBroker.oauthError = error;
        if (DeepLinkBroker.errorResolver) DeepLinkBroker.errorResolver(new Error(error));
      }
      return true;
    }
    if (uri.startsWith('mailhelper://mail/open')) {
      DeepLinkBroker.pushTarget = DeepLinkBroker.targetFromValues(
        DeepLinkBroker.queryValue(uri, 'accountId'), DeepLinkBroker.queryValue(uri, 'uid'),
        DeepLinkBroker.queryValue(uri, 'provider'), DeepLinkBroker.queryValue(uri, 'eventId'));
      return true;
    }
    return false;
  }

  static capturePush(accountId: string, uid: string, provider: string = '', eventId: string = ''): void {
    DeepLinkBroker.pushTarget = DeepLinkBroker.targetFromValues(accountId, uid, provider, eventId);
  }

  static notifyIncomingMail(accountId: string, uid: string,
    provider: string = '', eventId: string = ''): void {
    const target: PushNavigationTarget | undefined =
      DeepLinkBroker.targetFromValues(accountId, uid, provider, eventId);
    if (!target) return;
    const listeners: IncomingMailListener[] = DeepLinkBroker.incomingMailListeners.slice();
    for (let index: number = 0; index < listeners.length; index++) {
      listeners[index](target);
    }
  }

  static subscribeIncomingMail(listener: IncomingMailListener): void {
    if (!DeepLinkBroker.incomingMailListeners.includes(listener)) {
      DeepLinkBroker.incomingMailListeners.push(listener);
    }
  }

  static unsubscribeIncomingMail(listener: IncomingMailListener): void {
    DeepLinkBroker.incomingMailListeners =
      DeepLinkBroker.incomingMailListeners.filter((item: IncomingMailListener) => item !== listener);
  }

  static waitForOAuthGrant(timeoutMs: number = 5 * 60 * 1000): Promise<string> {
    if (DeepLinkBroker.oauthGrant.length > 0) {
      const grant: string = DeepLinkBroker.oauthGrant;
      DeepLinkBroker.oauthGrant = '';
      return Promise.resolve(grant);
    }
    if (DeepLinkBroker.oauthError.length > 0) {
      const error: string = DeepLinkBroker.oauthError;
      DeepLinkBroker.oauthError = '';
      return Promise.reject(new Error(error));
    }
    return new Promise<string>((resolve, reject) => {
      const timer: number = setTimeout(() => {
        DeepLinkBroker.grantResolver = undefined;
        DeepLinkBroker.errorResolver = undefined;
        reject(new Error('OAuth 登录等待超时，请重新尝试'));
      }, timeoutMs);
      DeepLinkBroker.grantResolver = (grant: string) => {
        clearTimeout(timer);
        DeepLinkBroker.oauthGrant = '';
        DeepLinkBroker.grantResolver = undefined;
        DeepLinkBroker.errorResolver = undefined;
        resolve(grant);
      };
      DeepLinkBroker.errorResolver = (error: Error) => {
        clearTimeout(timer);
        DeepLinkBroker.oauthError = '';
        DeepLinkBroker.grantResolver = undefined;
        DeepLinkBroker.errorResolver = undefined;
        reject(error);
      };
    });
  }

  static consumePushTarget(): PushNavigationTarget | undefined {
    const target: PushNavigationTarget | undefined = DeepLinkBroker.pushTarget;
    DeepLinkBroker.pushTarget = undefined;
    return target;
  }

  private static targetFromValues(accountId: string, uidText: string,
    provider: string, eventId: string): PushNavigationTarget | undefined {
    const uid: number = Number.parseInt(uidText, 10);
    if (accountId.length === 0 || Number.isNaN(uid) || uid <= 0) return undefined;
    return new PushNavigationTarget(accountId, uid, provider, eventId);
  }

  private static queryValue(uri: string, key: string): string {
    const queryStart: number = uri.indexOf('?');
    if (queryStart < 0) return '';
    const pairs: string[] = uri.substring(queryStart + 1).split('&');
    for (let index: number = 0; index < pairs.length; index++) {
      const separator: number = pairs[index].indexOf('=');
      const rawKey: string = separator >= 0 ? pairs[index].substring(0, separator) : pairs[index];
      if (decodeURIComponent(rawKey.replace(/\+/g, ' ')) === key) {
        const rawValue: string = separator >= 0 ? pairs[index].substring(separator + 1) : '';
        return decodeURIComponent(rawValue.replace(/\+/g, ' '));
      }
    }
    return '';
  }
}
