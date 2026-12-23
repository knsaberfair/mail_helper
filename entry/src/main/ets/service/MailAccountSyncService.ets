import { LocalMailRepository, MessageRemoteIdentity } from '../data/LocalMailRepository';
import { EmailAccount, EmailProviderType, MailAttachment, MailFolder, MailMessage } from '../model/MailModels';
import { AccountServerSettings, AuthenticationMethod, PendingMailOperation,
  PendingOperationType } from '../model/MailServerModels';
import { ImapClient, ImapMessagePage, ImapMessageRecord, ImapOperationResult } from './ImapClient';
import { describeError } from './ErrorFormatter';
import { OAuthResolvedCredential, OAuthService } from './OAuthService';
import { gmailBackendAccountId, GmailRelayClient } from './GmailRelayClient';

interface OAuthManagedMarker {
  backendManaged?: boolean;
  backendAccountId?: string;
}

export class AccountSyncResult {
  accountId: string;
  accountName: string;
  receivedCount: number;
  errorMessage: string;
  hasMoreHistory: boolean;
  fetchedCount: number;

  constructor(accountId: string, accountName: string, receivedCount: number = 0, errorMessage: string = '',
    hasMoreHistory: boolean = false, fetchedCount: number = 0) {
    this.accountId = accountId;
    this.accountName = accountName;
    this.receivedCount = receivedCount;
    this.errorMessage = errorMessage;
    this.hasMoreHistory = hasMoreHistory;
    this.fetchedCount = fetchedCount;
  }
}

export class MailAccountSyncService {
  private static gmailSyncs: Map<string, Promise<AccountSyncResult>> = new Map();
  private repository: LocalMailRepository;
  private oauthService: OAuthService = new OAuthService();

  constructor(repository: LocalMailRepository) {
    this.repository = repository;
  }

  private createClient(account: EmailAccount): ImapClient {
    return account.provider === EmailProviderType.GMAIL ? new GmailRelayClient(this.repository) : new ImapClient();
  }

  async needsInitialSync(account: EmailAccount): Promise<boolean> {
    return (await this.repository.getSetting(
      this.stateKey('initialized', account.id, MailFolder.INBOX), 'false')) !== 'true';
  }

  async ensureMessageBody(message: MailMessage): Promise<MailMessage> {
    const account: EmailAccount | undefined = (await this.repository.listAccounts())
      .find((item: EmailAccount) => item.id === message.accountId);
    if (!account || account.provider !== EmailProviderType.GMAIL) return message;
    if (message.plainBody.length > 0 || message.htmlBody.length > 0 || message.contentBlocks.length > 0 ||
      (await this.repository.getSetting(`gmail_body_cached_${message.id}`, 'false')) === 'true') return message;
    const identity: MessageRemoteIdentity | undefined = await this.repository.getMessageRemoteIdentity(message.id);
    if (!identity || identity.uid <= 0) return message;
    const settings: AccountServerSettings | undefined = await this.repository.getAccountServerSettings(account.id);
    if (!settings) throw new Error('Gmail 账户设置不存在');
    const credential: string = await this.resolveCredential(account, settings);
    const client: GmailRelayClient = new GmailRelayClient(this.repository);
    await client.connect(settings.incoming, account.email, credential);
    try {
      const validity: string = await this.repository.getSetting(
        this.stateKey('uidvalidity', account.id, identity.folder), '');
      const record: ImapMessageRecord = await client.fetchMessage(identity.folder, identity.uid, validity);
      const attachments: MailAttachment[] = record.attachments.map((item, index: number) =>
        new MailAttachment(`${message.id}_attachment_${index}`, '', item.name, item.mimeType,
          item.size, item.content, item.partId));
      await this.repository.cacheRemoteMessageBody(message.id, record.body, record.htmlBody,
        record.contentBlocks, attachments, record.hasAttachments);
      await this.repository.setSetting(`gmail_body_cached_${message.id}`, 'true');
      return (await this.repository.getMessage(message.id)) ?? message;
    } finally {
      await client.close();
    }
  }

  async isRealtimePushManaged(account: EmailAccount): Promise<boolean> {
    if (account.provider !== EmailProviderType.GMAIL && account.provider !== EmailProviderType.OUTLOOK) {
      return false;
    }
    try {
      const serialized: string = await this.repository.readAccountCredential(account.id);
      if (serialized.length === 0) return false;
      const credential: OAuthManagedMarker = JSON.parse(serialized) as OAuthManagedMarker;
      return credential.backendManaged === true && (credential.backendAccountId ?? '').length > 0;
    } catch (_error) {
      return false;
    }
  }

  async fetchAttachment(message: MailMessage, attachment: MailAttachment): Promise<MailAttachment> {
    const account: EmailAccount | undefined = (await this.repository.listAccounts())
      .find((item: EmailAccount) => item.id === message.accountId);
    if (!account) throw new Error('找不到附件所属邮箱账户');
    if (!account.syncEnabled) throw new Error('账户同步已暂停');
    const settings: AccountServerSettings | undefined =
      await this.repository.getAccountServerSettings(account.id);
    if (!settings || settings.incoming.host.length === 0) {
      throw new Error('缺少 IMAP 服务器配置');
    }
    const credential: string = await this.resolveCredential(account, settings);
    if (credential.length === 0) throw new Error('没有可用的邮箱授权凭据');
    const identity: MessageRemoteIdentity | undefined =
      await this.repository.getMessageRemoteIdentity(message.id);
    if (!identity || identity.uid <= 0) throw new Error('邮件没有可用的服务器 UID');
    const matchedIndex: RegExpMatchArray | null = attachment.id.match(/_attachment_(\d+)$/);
    const attachmentIndex: number = matchedIndex ? Number.parseInt(matchedIndex[1], 10) : 0;
    const client: ImapClient = this.createClient(account);
    try {
      const username: string = settings.incoming.username.length > 0 ? settings.incoming.username : account.email;
      await client.connect(settings.incoming, username, credential);
      const fetched = await client.fetchAttachment(identity.folder, identity.uid,
        attachment.name, Number.isNaN(attachmentIndex) ? 0 : attachmentIndex, attachment.partId);
      return this.repository.cacheAttachmentContent(message.id,
        new MailAttachment(attachment.id, '', fetched.name, fetched.mimeType,
          fetched.content.byteLength, fetched.content, fetched.partId));
    } finally {
      await client.close();
    }
  }

  async refreshAttachmentMetadata(message: MailMessage,
    localAttachments: MailAttachment[]): Promise<MailAttachment[]> {
    if (localAttachments.length === 0 || !localAttachments.some((attachment: MailAttachment) =>
      attachment.size <= 0 || attachment.partId.length === 0)) {
      return localAttachments;
    }
    const account: EmailAccount | undefined = (await this.repository.listAccounts())
      .find((item: EmailAccount) => item.id === message.accountId);
    if (!account || !account.syncEnabled) return localAttachments;
    const settings: AccountServerSettings | undefined =
      await this.repository.getAccountServerSettings(account.id);
    if (!settings || settings.incoming.host.length === 0) return localAttachments;
    const identity: MessageRemoteIdentity | undefined =
      await this.repository.getMessageRemoteIdentity(message.id);
    if (!identity || identity.uid <= 0) return localAttachments;
    const credential: string = await this.resolveCredential(account, settings);
    if (credential.length === 0) return localAttachments;
    const client: ImapClient = this.createClient(account);
    try {
      const username: string = settings.incoming.username.length > 0 ? settings.incoming.username : account.email;
      await client.connect(settings.incoming, username, credential);
      const remoteAttachments = await client.fetchAttachmentMetadata(identity.folder, identity.uid);
      const refreshed: MailAttachment[] = [];
      for (let index: number = 0; index < localAttachments.length; index++) {
        const local: MailAttachment = localAttachments[index];
        let remote = local.partId.length > 0 ? remoteAttachments.find((item) => item.partId === local.partId) :
          undefined;
        if (!remote) {
          remote = remoteAttachments.find((item) => item.name.trim().toLowerCase() ===
            local.name.trim().toLowerCase());
        }
        if (!remote && index < remoteAttachments.length) remote = remoteAttachments[index];
        refreshed.push(new MailAttachment(local.id, local.uri, remote?.name ?? local.name,
          remote?.mimeType ?? local.mimeType, remote?.size && remote.size > 0 ? remote.size : local.size,
          local.content, remote?.partId ?? local.partId));
      }
      await this.repository.updateAttachmentMetadata(message.id, refreshed);
      return refreshed;
    } finally {
      await client.close();
    }
  }

  async pushPendingOperations(account: EmailAccount): Promise<AccountSyncResult> {
    if (!account.syncEnabled) {
      return new AccountSyncResult(account.id, account.displayName, 0, '账户同步已暂停');
    }
    const settings: AccountServerSettings | undefined =
      await this.repository.getAccountServerSettings(account.id);
    if (!settings || settings.incoming.host.length === 0) {
      return new AccountSyncResult(account.id, account.displayName, 0, '缺少 IMAP 服务器配置');
    }
    let credential: string;
    try {
      credential = await this.resolveCredential(account, settings);
    } catch (error) {
      return new AccountSyncResult(account.id, account.displayName, 0, describeError(error));
    }
    if (credential.length === 0) {
      return new AccountSyncResult(account.id, account.displayName, 0, '没有可用的邮箱授权凭据');
    }
    const client: ImapClient = this.createClient(account);
    try {
      const username: string = settings.incoming.username.length > 0 ? settings.incoming.username : account.email;
      await client.connect(settings.incoming, username, credential);
      const operationError: string = await this.executePendingOperations(client, account.id);
      return new AccountSyncResult(account.id, account.displayName, 0, operationError);
    } catch (error) {
      return new AccountSyncResult(account.id, account.displayName, 0, describeError(error));
    } finally {
      await client.close();
    }
  }

  async synchronize(account: EmailAccount, onProgress?: () => Promise<void>): Promise<AccountSyncResult> {
    if (account.provider !== EmailProviderType.GMAIL) {
      return this.synchronizeAccount(account, onProgress);
    }
    const existing: Promise<AccountSyncResult> | undefined = MailAccountSyncService.gmailSyncs.get(account.id);
    if (existing) return existing;
    const pending: Promise<AccountSyncResult> = this.synchronizeAccount(account, onProgress);
    MailAccountSyncService.gmailSyncs.set(account.id, pending);
    try {
      return await pending;
    } finally {
      MailAccountSyncService.gmailSyncs.delete(account.id);
    }
  }

  private async synchronizeAccount(account: EmailAccount,
    onProgress?: () => Promise<void>): Promise<AccountSyncResult> {
    if (!account.syncEnabled) {
      return new AccountSyncResult(account.id, account.displayName, 0, '账户同步已暂停');
    }
    const settings: AccountServerSettings | undefined =
      await this.repository.getAccountServerSettings(account.id);
    if (!settings || settings.incoming.host.length === 0) {
      return new AccountSyncResult(account.id, account.displayName, 0, '缺少 IMAP 服务器配置');
    }
    let credential: string;
    try {
      credential = await this.resolveCredential(account, settings);
    } catch (error) {
      return new AccountSyncResult(account.id, account.displayName, 0, describeError(error));
    }
    if (credential.length === 0) {
      return new AccountSyncResult(account.id, account.displayName, 0, '没有可用的邮箱授权凭据');
    }
    const client: ImapClient = this.createClient(account);
    try {
      const username: string = settings.incoming.username.length > 0 ? settings.incoming.username : account.email;
      await client.connect(settings.incoming, username, credential);
      const operationError: string = await this.executePendingOperations(client, account.id);
      if (operationError.length > 0) {
        return new AccountSyncResult(account.id, account.displayName, 0,
          `待操作同步失败：${operationError}`);
      }
      const folders: MailFolder[] = [MailFolder.INBOX, MailFolder.SPAM, MailFolder.TRASH];
      const refreshCoremailDates: boolean = account.provider === EmailProviderType.NETEASE_163 &&
        (await this.repository.getSetting(`coremail_date_parser_v3_${account.id}`, 'false')) !== 'true';
      let insertedCount: number = 0;
      for (let folderIndex: number = 0; folderIndex < folders.length; folderIndex++) {
        const folder: MailFolder = folders[folderIndex];
        let page: ImapMessagePage;
        try {
          const initialized: boolean =
            (await this.repository.getSetting(this.stateKey('initialized', account.id, folder), 'false')) === 'true';
          const savedLastUid: number = Number.parseInt(
            await this.repository.getSetting(this.stateKey('last_uid', account.id, folder), '0'), 10);
          const savedUidValidity: string =
            await this.repository.getSetting(this.stateKey('uidvalidity', account.id, folder), '');
          if (!initialized || refreshCoremailDates) {
            page = await client.fetchInitial(folder, 30, 200);
          } else {
            page = await client.fetchIncremental(folder, Number.isNaN(savedLastUid) ? 0 : savedLastUid);
            if (savedUidValidity.length > 0 && page.uidValidity.length > 0 &&
              savedUidValidity !== page.uidValidity) {
              page = await client.fetchInitial(folder, 30, 200);
              await this.repository.setSetting(this.stateKey('history_complete', account.id, folder), 'false');
            } else if (!Number.isNaN(savedLastUid)) {
              page.highestUid = Math.max(savedLastUid, page.highestUid);
            }
          }
          insertedCount += await this.storeRecords(account, folder, page.records, onProgress);
          await this.saveSyncState(account.id, folder, page, initialized &&
            (savedUidValidity.length === 0 || savedUidValidity === page.uidValidity));
        } catch (error) {
          if (folder === MailFolder.INBOX) throw new Error(describeError(error));
          await this.repository.setSetting(`last_folder_error_${account.id}_${folder}`, describeError(error));
          continue;
        }
        await this.repository.setSetting(`last_folder_error_${account.id}_${folder}`, '');
      }
      if (refreshCoremailDates) {
        await this.repository.setSetting(`coremail_date_parser_v3_${account.id}`, 'true');
      }
      await this.repository.setSetting(`last_sync_${account.id}`, `${Date.now()}`);
      return new AccountSyncResult(account.id, account.displayName, insertedCount);
    } catch (error) {
      return new AccountSyncResult(account.id, account.displayName, 0, describeError(error));
    } finally {
      await client.close();
    }
  }

  async loadOlder(account: EmailAccount, folder: MailFolder, limit: number = 50): Promise<AccountSyncResult> {
    if (!account.syncEnabled) {
      return new AccountSyncResult(account.id, account.displayName, 0, '账户同步已暂停');
    }
    if (!this.isSynchronizedFolder(folder)) {
      return new AccountSyncResult(account.id, account.displayName, 0, '此文件夹暂不支持加载历史邮件');
    }
    const historyComplete: boolean =
      (await this.repository.getSetting(this.stateKey('history_complete', account.id, folder), 'false')) === 'true';
    if (historyComplete) {
      return new AccountSyncResult(account.id, account.displayName);
    }
    const settings: AccountServerSettings | undefined =
      await this.repository.getAccountServerSettings(account.id);
    if (!settings || settings.incoming.host.length === 0) {
      return new AccountSyncResult(account.id, account.displayName, 0, '缺少 IMAP 服务器配置');
    }
    let credential: string;
    try {
      credential = await this.resolveCredential(account, settings);
    } catch (error) {
      return new AccountSyncResult(account.id, account.displayName, 0, describeError(error));
    }
    if (credential.length === 0) {
      return new AccountSyncResult(account.id, account.displayName, 0, '没有可用的邮箱授权凭据');
    }
    const initialized: boolean =
      (await this.repository.getSetting(this.stateKey('initialized', account.id, folder), 'false')) === 'true';
    if (!initialized) {
      return new AccountSyncResult(account.id, account.displayName, 0, '请先同步当前邮箱文件夹');
    }
    const oldestUidValue: number = Number.parseInt(
      await this.repository.getSetting(this.stateKey('oldest_uid', account.id, folder), '0'), 10);
    const oldestUid: number = Number.isNaN(oldestUidValue) ? 0 : oldestUidValue;
    const savedUidValidity: string =
      await this.repository.getSetting(this.stateKey('uidvalidity', account.id, folder), '');
    const client: ImapClient = this.createClient(account);
    try {
      const username: string = settings.incoming.username.length > 0 ? settings.incoming.username : account.email;
      await client.connect(settings.incoming, username, credential);
      const page: ImapMessagePage = await client.fetchOlder(folder, oldestUid, limit);
      if (savedUidValidity.length > 0 && page.uidValidity.length > 0 &&
        savedUidValidity !== page.uidValidity) {
        return new AccountSyncResult(account.id, account.displayName, 0, '邮箱文件夹已重建，请先同步');
      }
      const insertedCount: number = await this.storeRecords(account, folder, page.records);
      if (page.lowestUid > 0) {
        await this.repository.setSetting(this.stateKey('oldest_uid', account.id, folder), `${page.lowestUid}`);
      }
      await this.repository.setSetting(this.stateKey('history_complete', account.id, folder),
        page.hasMore && page.records.length > 0 ? 'false' : 'true');
      return new AccountSyncResult(account.id, account.displayName, insertedCount, '',
        page.hasMore, page.records.length);
    } catch (error) {
      return new AccountSyncResult(account.id, account.displayName, 0, describeError(error));
    } finally {
      await client.close();
    }
  }

  private async saveSyncState(accountId: string, folder: MailFolder, page: ImapMessagePage,
    wasIncremental: boolean): Promise<void> {
    await this.repository.setSetting(this.stateKey('initialized', accountId, folder), 'true');
    await this.repository.setSetting(this.stateKey('last_uid', accountId, folder), `${page.highestUid}`);
    await this.repository.setSetting(this.stateKey('uidvalidity', accountId, folder), page.uidValidity);
    if (!wasIncremental) {
      await this.repository.setSetting(this.stateKey('oldest_uid', accountId, folder), `${page.lowestUid}`);
      await this.repository.setSetting(this.stateKey('history_complete', accountId, folder),
        page.hasMore ? 'false' : 'true');
    }
  }

  private async resolveCredential(account: EmailAccount, settings: AccountServerSettings): Promise<string> {
    const storedCredential: string = await this.repository.readAccountCredential(account.id);
    if (account.provider === EmailProviderType.GMAIL) {
      return gmailBackendAccountId(storedCredential);
    }
    if (storedCredential.length === 0 ||
      settings.incoming.authentication !== AuthenticationMethod.OAUTH2) {
      return storedCredential;
    }
    const resolved: OAuthResolvedCredential = await this.oauthService.resolveAccessToken(
      account.provider, storedCredential);
    if (resolved.wasRefreshed) {
      await this.repository.updateAccountCredential(account.id, resolved.serializedCredential);
    }
    return resolved.accessToken;
  }

  private async storeRecords(account: EmailAccount, folder: MailFolder,
    records: ImapMessageRecord[], onProgress?: () => Promise<void>): Promise<number> {
    const messages: MailMessage[] = [];
    const sortOrders: number[] = [];
    const remoteUids: number[] = [];
    const attachmentGroups: MailAttachment[][] = [];
    for (let index: number = 0; index < records.length; index++) {
      const record: ImapMessageRecord = records[index];
      const body: string = record.body;
      const preview: string = body.replace(/\s+/g, ' ').substring(0, 180);
      const messageId: string = folder === MailFolder.INBOX ? `imap_${account.id}_${record.uid}` :
        `imap_${account.id}_${folder}_${record.uid}`;
      messages.push(new MailMessage(messageId, account.id, folder,
        record.sender, record.recipients, record.subject, preview, body,
        this.displayTime(record.receivedAt), record.isRead, record.isStarred, record.hasAttachments,
        record.htmlBody, record.contentBlocks));
      const attachments: MailAttachment[] = [];
      for (let attachmentIndex: number = 0; attachmentIndex < record.attachments.length; attachmentIndex++) {
        const attachment = record.attachments[attachmentIndex];
        attachments.push(new MailAttachment(`${messageId}_attachment_${attachmentIndex}`, '', attachment.name,
          attachment.mimeType, attachment.size > 0 ? attachment.size : attachment.content.byteLength,
          attachment.content, attachment.partId));
      }
      attachmentGroups.push(attachments);
      sortOrders.push(record.receivedAt);
      remoteUids.push(Number.parseInt(record.uid, 10));
    }
    if (account.provider !== EmailProviderType.GMAIL) {
      return this.repository.upsertRemoteMessages(messages, sortOrders, remoteUids, attachmentGroups);
    }
    let count: number = 0;
    for (let offset: number = 0; offset < messages.length; offset += 25) {
      count += await this.repository.upsertRemoteMessages(messages.slice(offset, offset + 25),
        sortOrders.slice(offset, offset + 25), remoteUids.slice(offset, offset + 25), [], true);
      if (onProgress) {
        await onProgress().catch(() => {});
      }
    }
    return count;
  }

  private stateKey(name: string, accountId: string, folder: MailFolder): string {
    return `sync_${name}_v6_${accountId}_${folder}`;
  }

  private isSynchronizedFolder(folder: MailFolder): boolean {
    return folder === MailFolder.INBOX || folder === MailFolder.SPAM || folder === MailFolder.TRASH;
  }

  private async executePendingOperations(client: ImapClient, accountId: string): Promise<string> {
    const operations: PendingMailOperation[] = await this.repository.listPendingOperations(accountId);
    let firstError: string = '';
    for (let operationIndex: number = 0; operationIndex < operations.length; operationIndex++) {
      const operation: PendingMailOperation = operations[operationIndex];
      if (operation.type === PendingOperationType.SEND) {
        continue;
      }
      try {
        const identity: MessageRemoteIdentity | undefined =
          await this.repository.getMessageRemoteIdentity(operation.messageId);
        if (!identity) {
          throw new Error('找不到邮件对应的服务器 UID');
        }
        const result: ImapOperationResult = await client.execute(operation, identity.uid, identity.folder);
        await this.repository.updateMessageRemoteIdentity(
          operation.messageId, result.remoteUid, result.remoteFolder);
        await this.repository.acknowledgePendingOperation(operation.id);
      } catch (error) {
        await this.repository.recordPendingOperationFailure(operation.id);
        if (firstError.length === 0) {
          firstError = describeError(error);
        }
        break;
      }
    }
    return firstError;
  }

  private displayTime(timestamp: number): string {
    const date: Date = new Date(timestamp);
    const now: Date = new Date();
    const hour: string = `${date.getHours()}`.padStart(2, '0');
    const minute: string = `${date.getMinutes()}`.padStart(2, '0');
    if (date.getFullYear() === now.getFullYear() && date.getMonth() === now.getMonth() &&
      date.getDate() === now.getDate()) {
      return `${hour}:${minute}`;
    }
    return `${date.getMonth() + 1}月${date.getDate()}日 ${hour}:${minute}`;
  }
}
