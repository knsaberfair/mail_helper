import { Context } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';
import { CredentialVault, HuksCredentialVault, MemoryCredentialVault } from '../security/CredentialVault';
import { DraftMessage, EmailAccount, EmailProviderType, MailAddress, MailAttachment, MailFolder,
  MailContentBlock, MailContentBlockType, MailMessage } from '../model/MailModels';
import { AccountServerSettings, AuthenticationMethod, ConnectionSecurity, MailProtocol, MailServerSettings,
  PendingMailOperation, PendingOperationType } from '../model/MailServerModels';
import { findProvider } from '../model/ProviderConfig';
import { MailRepository } from './MailRepository';
import { PendingOperationStore } from './PendingOperationStore';
import { MimeHeaderDecoder } from '../service/MimeHeaderDecoder';
import { describeError, errorCode } from '../service/ErrorFormatter';

const DATABASE_NAME: string = 'mail_helper.db';
const DATABASE_VERSION: number = 10;

export class MessageRemoteIdentity {
  uid: number;
  folder: MailFolder;

  constructor(uid: number, folder: MailFolder) {
    this.uid = uid;
    this.folder = folder;
  }
}

export class LocalMailRepository implements MailRepository, PendingOperationStore {
  private static instance: LocalMailRepository = new LocalMailRepository();
  private store?: relationalStore.RdbStore = undefined;
  private initialization?: Promise<void> = undefined;
  private vault: CredentialVault = new MemoryCredentialVault();
  private operationSequence: number = 0;
  private headerDecoder: MimeHeaderDecoder = new MimeHeaderDecoder();
  private filesDir: string = '';

  private constructor() {
  }

  static shared(): LocalMailRepository {
    return LocalMailRepository.instance;
  }

  initialize(context: Context): Promise<void> {
    if (this.store) {
      return Promise.resolve();
    }
    if (!this.initialization) {
      this.initialization = this.openDatabase(context);
    }
    return this.initialization;
  }

  private async openDatabase(context: Context): Promise<void> {
    this.filesDir = context.filesDir;
    this.vault = new HuksCredentialVault(context);
    const config: relationalStore.StoreConfig = {
      name: DATABASE_NAME,
      securityLevel: relationalStore.SecurityLevel.S2
    };
    this.store = await this.openStore(context, config);
    await this.createSchema();
  }

  private requireStore(): relationalStore.RdbStore {
    if (!this.store) {
      throw new Error('邮件数据库尚未初始化');
    }
    return this.store;
  }

  private async openStore(context: Context, config: relationalStore.StoreConfig):
    Promise<relationalStore.RdbStore> {
    try {
      return await relationalStore.getRdbStore(context, config);
    } catch (error) {
      throw new Error(`无法打开邮件数据库：${describeError(error as Object)}`);
    }
  }

  private databaseVersion(store: relationalStore.RdbStore): number {
    try {
      return store.version;
    } catch (error) {
      throw new Error(`无法读取数据库版本：${describeError(error as Object)}`);
    }
  }

  private setDatabaseVersion(store: relationalStore.RdbStore, version: number): void {
    try {
      store.version = version;
    } catch (error) {
      throw new Error(`无法更新数据库版本：${describeError(error as Object)}`);
    }
  }

  private async executeSql(sql: string, args: relationalStore.ValueType[] = []): Promise<void> {
    try {
      await this.requireStore().executeSql(sql, args);
    } catch (error) {
      throw new Error(`邮件数据库写入失败：${describeError(error as Object)}`);
    }
  }

  private async querySql(sql: string, args: relationalStore.ValueType[] = []):
    Promise<relationalStore.ResultSet> {
    try {
      return await this.requireStore().querySql(sql, args);
    } catch (error) {
      throw new Error(`邮件数据库查询失败：${describeError(error as Object)}`);
    }
  }

  private resultFirst(result: relationalStore.ResultSet): boolean {
    try {
      return result.goToFirstRow();
    } catch (error) {
      throw new Error(`无法读取邮件数据库首行：${describeError(error as Object)}`);
    }
  }

  private resultNext(result: relationalStore.ResultSet): boolean {
    try {
      return result.goToNextRow();
    } catch (error) {
      throw new Error(`无法读取邮件数据库下一行：${describeError(error as Object)}`);
    }
  }

  private resultString(result: relationalStore.ResultSet, column: string): string {
    try {
      return result.getString(result.getColumnIndex(column));
    } catch (error) {
      throw new Error(`无法读取邮件数据库字段 ${column}：${describeError(error as Object)}`);
    }
  }

  private resultLong(result: relationalStore.ResultSet, column: string): number {
    try {
      return result.getLong(result.getColumnIndex(column));
    } catch (error) {
      throw new Error(`无法读取邮件数据库字段 ${column}：${describeError(error as Object)}`);
    }
  }

  private closeResult(result: relationalStore.ResultSet): void {
    try {
      result.close();
    } catch (_error) {
      // Closing a consumed cursor is best-effort and must not hide the query result.
    }
  }

  private async createSchema(): Promise<void> {
    const store: relationalStore.RdbStore = this.requireStore();
    const previousVersion: number = this.databaseVersion(store);
    await this.executeSql(`CREATE TABLE IF NOT EXISTS accounts (
      id TEXT PRIMARY KEY,
      email TEXT NOT NULL,
      display_name TEXT NOT NULL,
      provider TEXT NOT NULL,
      color TEXT NOT NULL,
      credential_ref TEXT NOT NULL DEFAULT '',
      sync_enabled INTEGER NOT NULL DEFAULT 1,
      incoming_host TEXT NOT NULL DEFAULT '',
      incoming_port INTEGER NOT NULL DEFAULT 993,
      incoming_security TEXT NOT NULL DEFAULT 'tls',
      incoming_authentication TEXT NOT NULL DEFAULT 'password',
      incoming_username TEXT NOT NULL DEFAULT '',
      outgoing_host TEXT NOT NULL DEFAULT '',
      outgoing_port INTEGER NOT NULL DEFAULT 465,
      outgoing_security TEXT NOT NULL DEFAULT 'tls',
      outgoing_authentication TEXT NOT NULL DEFAULT 'password',
      outgoing_username TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL
    )`);
    await this.executeSql(`CREATE TABLE IF NOT EXISTS messages (
      id TEXT PRIMARY KEY,
      account_id TEXT NOT NULL,
      folder TEXT NOT NULL,
      sender_name TEXT NOT NULL,
      sender_address TEXT NOT NULL,
      recipient_name TEXT NOT NULL DEFAULT '',
      recipient_address TEXT NOT NULL DEFAULT '',
      subject TEXT NOT NULL DEFAULT '',
      preview TEXT NOT NULL DEFAULT '',
      plain_body TEXT NOT NULL DEFAULT '',
      html_body TEXT NOT NULL DEFAULT '',
      content_json TEXT NOT NULL DEFAULT '[]',
      received_at TEXT NOT NULL DEFAULT '',
      is_read INTEGER NOT NULL DEFAULT 0,
      is_starred INTEGER NOT NULL DEFAULT 0,
      has_attachments INTEGER NOT NULL DEFAULT 0,
      request_read_receipt INTEGER NOT NULL DEFAULT 0,
      remote_uid INTEGER NOT NULL DEFAULT 0,
      remote_folder TEXT NOT NULL DEFAULT '',
      sort_order INTEGER NOT NULL,
      FOREIGN KEY(account_id) REFERENCES accounts(id) ON DELETE CASCADE
    )`);
    await this.executeSql(`CREATE INDEX IF NOT EXISTS idx_messages_folder_account
      ON messages(folder, account_id, sort_order DESC)`);
    await this.executeSql(`CREATE TABLE IF NOT EXISTS message_addresses (
      message_id TEXT NOT NULL,
      address_type TEXT NOT NULL,
      position INTEGER NOT NULL,
      display_name TEXT NOT NULL DEFAULT '',
      address TEXT NOT NULL,
      PRIMARY KEY(message_id, address_type, position),
      FOREIGN KEY(message_id) REFERENCES messages(id) ON DELETE CASCADE
    )`);
    await this.executeSql(`CREATE INDEX IF NOT EXISTS idx_message_addresses_message
      ON message_addresses(message_id, address_type, position)`);
    await this.executeSql(`CREATE TABLE IF NOT EXISTS message_attachments (
      id TEXT PRIMARY KEY,
      message_id TEXT NOT NULL,
      uri TEXT NOT NULL,
      display_name TEXT NOT NULL,
      mime_type TEXT NOT NULL DEFAULT 'application/octet-stream',
      size INTEGER NOT NULL DEFAULT 0,
      part_id TEXT NOT NULL DEFAULT '',
      position INTEGER NOT NULL,
      FOREIGN KEY(message_id) REFERENCES messages(id) ON DELETE CASCADE
    )`);
    await this.executeSql(`CREATE INDEX IF NOT EXISTS idx_message_attachments_message
      ON message_attachments(message_id, position)`);
    await this.executeSql(`CREATE TABLE IF NOT EXISTS pending_operations (
      id TEXT PRIMARY KEY,
      account_id TEXT NOT NULL,
      message_id TEXT NOT NULL DEFAULT '',
      operation_type TEXT NOT NULL,
      payload TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL,
      retry_count INTEGER NOT NULL DEFAULT 0
    )`);
    await this.executeSql(`CREATE TABLE IF NOT EXISTS app_settings (
      setting_key TEXT PRIMARY KEY,
      setting_value TEXT NOT NULL
    )`);
    if (previousVersion < 2) {
      await this.executeSql(`INSERT OR IGNORE INTO message_addresses
        (message_id, address_type, position, display_name, address)
        SELECT id, 'to', 0, recipient_name, recipient_address FROM messages
        WHERE recipient_address <> ''`);
    }
    if (previousVersion > 0 && previousVersion < 3) {
      await this.executeSql(
        'ALTER TABLE messages ADD COLUMN request_read_receipt INTEGER NOT NULL DEFAULT 0');
    }
    if (previousVersion > 0 && previousVersion < 5) {
      await this.executeSql("ALTER TABLE accounts ADD COLUMN incoming_host TEXT NOT NULL DEFAULT ''");
      await this.executeSql('ALTER TABLE accounts ADD COLUMN incoming_port INTEGER NOT NULL DEFAULT 993');
      await this.executeSql("ALTER TABLE accounts ADD COLUMN incoming_security TEXT NOT NULL DEFAULT 'tls'");
      await this.executeSql(
        "ALTER TABLE accounts ADD COLUMN incoming_authentication TEXT NOT NULL DEFAULT 'password'");
      await this.executeSql("ALTER TABLE accounts ADD COLUMN incoming_username TEXT NOT NULL DEFAULT ''");
      await this.executeSql("ALTER TABLE accounts ADD COLUMN outgoing_host TEXT NOT NULL DEFAULT ''");
      await this.executeSql('ALTER TABLE accounts ADD COLUMN outgoing_port INTEGER NOT NULL DEFAULT 465');
      await this.executeSql("ALTER TABLE accounts ADD COLUMN outgoing_security TEXT NOT NULL DEFAULT 'tls'");
      await this.executeSql(
        "ALTER TABLE accounts ADD COLUMN outgoing_authentication TEXT NOT NULL DEFAULT 'password'");
      await this.executeSql("ALTER TABLE accounts ADD COLUMN outgoing_username TEXT NOT NULL DEFAULT ''");
    }
    if (previousVersion > 0 && previousVersion < 6) {
      await this.executeSql("ALTER TABLE messages ADD COLUMN html_body TEXT NOT NULL DEFAULT ''");
    }
    if (previousVersion > 0 && previousVersion < 7) {
      const demoAccountIds: string = "'account_qq','account_163','account_gmail','account_outlook'";
      await this.executeSql(`DELETE FROM message_attachments WHERE message_id IN
        (SELECT id FROM messages WHERE account_id IN (${demoAccountIds}))`);
      await this.executeSql(`DELETE FROM message_addresses WHERE message_id IN
        (SELECT id FROM messages WHERE account_id IN (${demoAccountIds}))`);
      await this.executeSql(`DELETE FROM pending_operations WHERE account_id IN (${demoAccountIds})`);
      await this.executeSql(`DELETE FROM messages WHERE account_id IN (${demoAccountIds})`);
      await this.executeSql(`DELETE FROM accounts WHERE
        (id = 'account_qq' AND email = 'hello@qq.com') OR
        (id = 'account_163' AND email = 'work_account@163.com') OR
        (id = 'account_gmail' AND email = 'hello@gmail.com') OR
        (id = 'account_outlook' AND email = 'business@outlook.com')`);
    }
    if (previousVersion > 0 && previousVersion < 8) {
      await this.executeSql('ALTER TABLE messages ADD COLUMN remote_uid INTEGER NOT NULL DEFAULT 0');
      await this.executeSql("ALTER TABLE messages ADD COLUMN remote_folder TEXT NOT NULL DEFAULT ''");
    }
    if (previousVersion > 0 && previousVersion < 9) {
      await this.executeSql("ALTER TABLE messages ADD COLUMN content_json TEXT NOT NULL DEFAULT '[]'");
    }
    if (previousVersion > 0 && previousVersion < 10) {
      await this.executeSql("ALTER TABLE message_attachments ADD COLUMN part_id TEXT NOT NULL DEFAULT ''");
    }
    await this.executeSql(`CREATE INDEX IF NOT EXISTS idx_messages_remote_identity
      ON messages(account_id, remote_folder, remote_uid)`);
    this.setDatabaseVersion(store, DATABASE_VERSION);
  }

  private async insertAccount(account: EmailAccount, createdAt: number = Date.now(),
    settings?: AccountServerSettings): Promise<void> {
    const providerSettings = findProvider(account.provider);
    const incoming: MailServerSettings = settings?.incoming ?? providerSettings.incoming ??
      new MailServerSettings(MailProtocol.IMAP, '', 993, ConnectionSecurity.TLS,
        AuthenticationMethod.PASSWORD, account.email);
    const outgoing: MailServerSettings = settings?.outgoing ?? providerSettings.outgoing ??
      new MailServerSettings(MailProtocol.SMTP, '', 465, ConnectionSecurity.TLS,
        AuthenticationMethod.PASSWORD, account.email);
    await this.executeSql(
      `INSERT OR REPLACE INTO accounts
      (id, email, display_name, provider, color, credential_ref, sync_enabled,
       incoming_host, incoming_port, incoming_security, incoming_authentication, incoming_username,
       outgoing_host, outgoing_port, outgoing_security, outgoing_authentication, outgoing_username, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [account.id, account.email, account.displayName, account.provider, account.color,
        account.credentialRef, account.syncEnabled ? 1 : 0,
        incoming.host, incoming.port, incoming.security, incoming.authentication,
        incoming.username.length > 0 ? incoming.username : account.email,
        outgoing.host, outgoing.port, outgoing.security, outgoing.authentication,
        outgoing.username.length > 0 ? outgoing.username : account.email, createdAt]
    );
  }

  private async insertMessage(message: MailMessage, sortOrder: number = Date.now(),
    cc: MailAddress[] = [], bcc: MailAddress[] = [], attachments: MailAttachment[] = [],
    requestReadReceipt: boolean = false, remoteUid: number = 0,
    remoteFolder: string = ''): Promise<void> {
    const recipient: MailAddress = message.recipients.length > 0 ? message.recipients[0] : new MailAddress('', '');
    await this.executeSql(
      `INSERT OR REPLACE INTO messages
      (id, account_id, folder, sender_name, sender_address, recipient_name, recipient_address,
       subject, preview, plain_body, html_body, content_json, received_at, is_read, is_starred, has_attachments,
       request_read_receipt, remote_uid, remote_folder, sort_order)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [message.id, message.accountId, message.folder, message.sender.name, message.sender.address,
        recipient.name, recipient.address, message.subject, message.preview, message.plainBody,
        message.htmlBody, JSON.stringify(message.contentBlocks), message.receivedAt,
        message.isRead ? 1 : 0, message.isStarred ? 1 : 0,
        attachments.length > 0 || message.hasAttachments ? 1 : 0, requestReadReceipt ? 1 : 0,
        remoteUid, remoteFolder, sortOrder]
    );
    await this.replaceAddresses(message.id, message.recipients, cc, bcc);
    await this.replaceAttachments(message.id, attachments);
  }

  private async replaceAttachments(messageId: string, attachments: MailAttachment[]): Promise<void> {
    await this.executeSql('DELETE FROM message_attachments WHERE message_id = ?', [messageId]);
    for (let index: number = 0; index < attachments.length; index++) {
      const attachment: MailAttachment = this.persistAttachment(messageId, attachments[index], index);
      await this.executeSql(
        `INSERT INTO message_attachments
        (id, message_id, uri, display_name, mime_type, size, part_id, position)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
        [attachment.id, messageId, attachment.uri, attachment.name, attachment.mimeType,
          attachment.size, attachment.partId, index]
      );
    }
  }

  private persistAttachment(messageId: string, attachment: MailAttachment, position: number): MailAttachment {
    if (attachment.uri.length > 0 || attachment.content.byteLength === 0 || this.filesDir.length === 0) {
      return attachment;
    }
    const directory: string = `${this.filesDir}/attachments/${this.safePathSegment(messageId)}`;
    try {
      fileIo.mkdirSync(directory, true);
    } catch (mkdirError) {
      if (!this.isFileExistsError(mkdirError as Object)) {
        throw new Error(`无法创建附件缓存目录：${describeError(mkdirError as Object)}`);
      }
    }
    const fileName: string = `${position}_${this.safePathSegment(attachment.name)}`;
    const path: string = `${directory}/${fileName}`;
    let file: fileIo.File | undefined = undefined;
    try {
      file = fileIo.openSync(path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    } catch (openError) {
      if (!this.isFileExistsError(openError as Object)) {
        throw new Error(`无法创建附件缓存文件：${describeError(openError as Object)}`);
      }
      // The same attachment may be fetched again. Reopen the existing cache file
      // without CREATE and replace its previous content.
      try {
        file = fileIo.openSync(path, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      } catch (reopenError) {
        throw new Error(`无法打开附件缓存文件：${describeError(reopenError as Object)}`);
      }
    }
    try {
      const contentBuffer: ArrayBuffer = attachment.content.byteOffset === 0 &&
        attachment.content.byteLength === attachment.content.buffer.byteLength ?
        attachment.content.buffer as ArrayBuffer : attachment.content.slice().buffer as ArrayBuffer;
      fileIo.writeSync(file.fd, contentBuffer);
    } catch (writeError) {
      throw new Error(`无法写入附件缓存文件：${describeError(writeError as Object)}`);
    } finally {
      try {
        if (file) fileIo.closeSync(file);
      } catch (_closeError) {
      }
    }
    return new MailAttachment(attachment.id, `file://${path}`, attachment.name, attachment.mimeType,
      attachment.content.byteLength, new Uint8Array(0), attachment.partId);
  }

  async cacheAttachmentContent(messageId: string, attachment: MailAttachment): Promise<MailAttachment> {
    const result: relationalStore.ResultSet = await this.querySql(
      'SELECT position FROM message_attachments WHERE id = ? AND message_id = ? LIMIT 1',
      [attachment.id, messageId]);
    let position: number = 0;
    try {
      if (this.resultFirst(result)) {
        position = this.resultLong(result, 'position');
      }
    } finally {
      this.closeResult(result);
    }
    const cached: MailAttachment = this.persistAttachment(messageId, attachment, position);
    if (cached.uri.length === 0) {
      throw new Error('附件内容为空，无法保存到本地缓存');
    }
    await this.executeSql(
      `UPDATE message_attachments SET uri = ?, display_name = ?, mime_type = ?, size = ?, part_id = ?
       WHERE id = ? AND message_id = ?`,
      [cached.uri, cached.name, cached.mimeType, cached.size, cached.partId, cached.id, messageId]);
    return cached;
  }

  private safePathSegment(value: string): string {
    const sanitized: string = value.replace(/[^A-Za-z0-9._-]/g, '_').replace(/^\.+/, '');
    return sanitized.length > 0 ? sanitized.substring(0, 160) : 'attachment';
  }

  private isFileExistsError(error: Object): boolean {
    const description: string = describeError(error);
    return errorCode(error) === 13900015 || description.includes('13900015') ||
      description.toLowerCase().includes('file exists');
  }

  private async replaceAddresses(messageId: string, to: MailAddress[], cc: MailAddress[],
    bcc: MailAddress[]): Promise<void> {
    const store: relationalStore.RdbStore = this.requireStore();
    await this.executeSql('DELETE FROM message_addresses WHERE message_id = ?', [messageId]);
    await this.insertAddresses(messageId, 'to', to);
    await this.insertAddresses(messageId, 'cc', cc);
    await this.insertAddresses(messageId, 'bcc', bcc);
  }

  private async insertAddresses(messageId: string, type: string, addresses: MailAddress[]): Promise<void> {
    for (let index: number = 0; index < addresses.length; index++) {
      if (addresses[index].address.trim().length === 0) {
        continue;
      }
      await this.executeSql(
        `INSERT INTO message_addresses
        (message_id, address_type, position, display_name, address) VALUES (?, ?, ?, ?, ?)`,
        [messageId, type, index, addresses[index].name, addresses[index].address]
      );
    }
  }

  private parseAddresses(value: string): MailAddress[] {
    if (value.trim().length === 0) {
      return [];
    }
    return value.split(/[;,，；\r\n]+/).map((address: string) => new MailAddress('', address.trim()))
      .filter((address: MailAddress) => address.address.length > 0);
  }

  private async addressText(messageId: string, type: string): Promise<string> {
    const result: relationalStore.ResultSet = await this.querySql(
      `SELECT address FROM message_addresses WHERE message_id = ? AND address_type = ?
       ORDER BY position ASC`, [messageId, type]);
    const addresses: string[] = [];
    try {
      while (this.resultNext(result)) {
        addresses.push(this.resultString(result, 'address'));
      }
    } finally {
      this.closeResult(result);
    }
    return addresses.join(', ');
  }

  private mapMessage(result: relationalStore.ResultSet): MailMessage {
    const recipient: MailAddress = new MailAddress(
      this.headerDecoder.decode(this.resultString(result, 'recipient_name')),
      this.resultString(result, 'recipient_address')
    );
    return new MailMessage(
      this.resultString(result, 'id'),
      this.resultString(result, 'account_id'),
      this.resultString(result, 'folder') as MailFolder,
      new MailAddress(this.headerDecoder.decode(this.resultString(result, 'sender_name')),
        this.resultString(result, 'sender_address')),
      [recipient],
      this.headerDecoder.decode(this.resultString(result, 'subject')),
      this.resultString(result, 'preview'),
      this.resultString(result, 'plain_body'),
      this.resultString(result, 'received_at'),
      this.resultLong(result, 'is_read') === 1,
      this.resultLong(result, 'is_starred') === 1,
      this.resultLong(result, 'has_attachments') === 1,
      this.resultString(result, 'html_body'),
      this.parseContentBlocks(this.resultString(result, 'content_json'))
    );
  }

  private parseContentBlocks(value: string): MailContentBlock[] {
    try {
      const parsed: MailContentBlock[] = JSON.parse(value) as MailContentBlock[];
      const blocks: MailContentBlock[] = [];
      for (let index: number = 0; index < parsed.length; index++) {
        const item: MailContentBlock = parsed[index];
        blocks.push(new MailContentBlock(item.type as MailContentBlockType, item.text ?? '', item.level ?? 0,
          item.url ?? '', item.ordered ?? false, item.position ?? 0, item.rows ?? []));
      }
      return blocks;
    } catch (_error) {
      return [];
    }
  }

  private async enqueueOperation(accountId: string, messageId: string, type: PendingOperationType,
    payload: string = ''): Promise<void> {
    this.operationSequence++;
    await this.executeSql(
      `INSERT INTO pending_operations
      (id, account_id, message_id, operation_type, payload, created_at, retry_count)
      VALUES (?, ?, ?, ?, ?, ?, 0)`,
      [`operation_${Date.now()}_${this.operationSequence}`, accountId, messageId, type, payload, Date.now()]
    );
  }

  async listAccounts(): Promise<EmailAccount[]> {
    const result: relationalStore.ResultSet = await this.querySql(
      `SELECT a.*,
       (SELECT COUNT(*) FROM messages m
        WHERE m.account_id = a.id AND m.folder = ? AND m.is_read = 0) AS unread_count
       FROM accounts a ORDER BY a.created_at ASC`, [MailFolder.INBOX]
    );
    const accounts: EmailAccount[] = [];
    try {
      while (this.resultNext(result)) {
        accounts.push(new EmailAccount(
          this.resultString(result, 'id'),
          this.resultString(result, 'email'),
          this.resultString(result, 'display_name'),
          this.resultString(result, 'provider') as EmailProviderType,
          this.resultString(result, 'color'),
          this.resultString(result, 'credential_ref'),
          this.resultLong(result, 'unread_count'),
          this.resultLong(result, 'sync_enabled') === 1
        ));
      }
    } finally {
      this.closeResult(result);
    }
    return accounts;
  }

  async listMessages(accountId: string, folder: MailFolder): Promise<MailMessage[]> {
    let sql: string = 'SELECT * FROM messages WHERE folder = ?';
    const args: relationalStore.ValueType[] = [folder];
    if (accountId !== 'all') {
      sql += ' AND account_id = ?';
      args.push(accountId);
    }
    sql += ' ORDER BY sort_order DESC';
    const result: relationalStore.ResultSet = await this.querySql(sql, args);
    const messages: MailMessage[] = [];
    try {
      while (this.resultNext(result)) {
        messages.push(this.mapMessage(result));
      }
    } finally {
      this.closeResult(result);
    }
    return messages;
  }

  async listStarredMessages(accountId: string): Promise<MailMessage[]> {
    let sql: string = 'SELECT * FROM messages WHERE is_starred = 1';
    const args: relationalStore.ValueType[] = [];
    if (accountId !== 'all') {
      sql += ' AND account_id = ?';
      args.push(accountId);
    }
    sql += ' ORDER BY sort_order DESC';
    const result: relationalStore.ResultSet = await this.querySql(sql, args);
    const messages: MailMessage[] = [];
    try {
      while (this.resultNext(result)) {
        messages.push(this.mapMessage(result));
      }
    } finally {
      this.closeResult(result);
    }
    return messages;
  }

  async getMessage(messageId: string): Promise<MailMessage | undefined> {
    const result: relationalStore.ResultSet = await this.querySql(
      'SELECT * FROM messages WHERE id = ? LIMIT 1', [messageId]);
    let message: MailMessage | undefined = undefined;
    try {
      if (this.resultFirst(result)) {
        message = this.mapMessage(result);
      }
    } finally {
      this.closeResult(result);
    }
    if (message) {
      const recipients: MailAddress[] = await this.listMessageAddresses(messageId, 'to');
      if (recipients.length > 0) {
        message.recipients = recipients;
      }
    }
    return message;
  }

  async listMessageAddresses(messageId: string, type: string): Promise<MailAddress[]> {
    const result: relationalStore.ResultSet = await this.querySql(
      `SELECT display_name, address FROM message_addresses
       WHERE message_id = ? AND address_type = ? ORDER BY position ASC`, [messageId, type]);
    const addresses: MailAddress[] = [];
    try {
      while (this.resultNext(result)) {
        addresses.push(new MailAddress(
          this.headerDecoder.decode(this.resultString(result, 'display_name')),
          this.resultString(result, 'address')
        ));
      }
    } finally {
      this.closeResult(result);
    }
    return addresses;
  }

  async getDraft(messageId: string): Promise<DraftMessage | undefined> {
    const message: MailMessage | undefined = await this.getMessage(messageId);
    if (!message || message.folder !== MailFolder.DRAFTS) {
      return undefined;
    }
    const to: string = await this.addressText(messageId, 'to');
    const cc: string = await this.addressText(messageId, 'cc');
    const bcc: string = await this.addressText(messageId, 'bcc');
    const attachments: MailAttachment[] = await this.listAttachments(messageId);
    const result: relationalStore.ResultSet = await this.querySql(
      'SELECT request_read_receipt FROM messages WHERE id = ? LIMIT 1', [messageId]);
    let requestReadReceipt: boolean = false;
    try {
      if (this.resultFirst(result)) {
        requestReadReceipt = this.resultLong(result, 'request_read_receipt') === 1;
      }
    } finally {
      this.closeResult(result);
    }
    return new DraftMessage(message.accountId, to, cc, message.subject, message.plainBody, bcc,
      message.id, attachments, requestReadReceipt);
  }

  async listAttachments(messageId: string): Promise<MailAttachment[]> {
    const result: relationalStore.ResultSet = await this.querySql(
      'SELECT * FROM message_attachments WHERE message_id = ? ORDER BY position ASC', [messageId]);
    const attachments: MailAttachment[] = [];
    try {
      while (this.resultNext(result)) {
        attachments.push(new MailAttachment(
          this.resultString(result, 'id'),
          this.resultString(result, 'uri'),
          this.resultString(result, 'display_name'),
          this.resultString(result, 'mime_type'),
          this.resultLong(result, 'size'),
          new Uint8Array(0),
          this.resultString(result, 'part_id')
        ));
      }
    } finally {
      this.closeResult(result);
    }
    return attachments;
  }

  async updateAttachmentMetadata(messageId: string, attachments: MailAttachment[]): Promise<void> {
    for (let index: number = 0; index < attachments.length; index++) {
      const attachment: MailAttachment = attachments[index];
      await this.executeSql(
        `UPDATE message_attachments SET display_name = ?, mime_type = ?, size = ?, part_id = ?
         WHERE id = ? AND message_id = ?`,
        [attachment.name, attachment.mimeType, attachment.size, attachment.partId, attachment.id, messageId]);
    }
  }

  async upsertRemoteMessages(messages: MailMessage[], sortOrders: number[], remoteUids: number[],
    attachmentGroups: MailAttachment[][] = [], summaryOnly: boolean = false): Promise<number> {
    let insertedCount: number = 0;
    for (let index: number = 0; index < messages.length; index++) {
      const remoteUid: number = remoteUids[index] ?? 0;
      const existingId: string = await this.findMessageIdByRemoteIdentity(
        messages[index].accountId, messages[index].folder, remoteUid);
      if (existingId.length > 0) {
        messages[index].id = existingId;
      }
      const existing: MailMessage | undefined = await this.getMessage(messages[index].id);
      if (!existing) {
        insertedCount++;
      }
      if (existing && summaryOnly) {
        // Header refresh must not erase downloaded bodies or cached attachment files.
        await this.executeSql(`UPDATE messages SET sender_name = ?, sender_address = ?, subject = ?,
          received_at = ?, sort_order = ?, is_read = ?, is_starred = ?, has_attachments = ? WHERE id = ?`,
          [messages[index].sender.name, messages[index].sender.address, messages[index].subject,
            messages[index].receivedAt, sortOrders[index] ?? Date.now(), messages[index].isRead ? 1 : 0,
            messages[index].isStarred ? 1 : 0, messages[index].hasAttachments ? 1 : 0, existing.id]);
        continue;
      }
      await this.insertMessage(messages[index], sortOrders[index] ?? Date.now(), [], [],
        attachmentGroups[index] ?? [], false,
        remoteUid, messages[index].folder);
    }
    return insertedCount;
  }

  async cacheRemoteMessageBody(messageId: string, plain: string, html: string,
    blocks: MailContentBlock[], attachments: MailAttachment[], hasAttachments: boolean): Promise<void> {
    const previous: MailAttachment[] = await this.listAttachments(messageId);
    const merged: MailAttachment[] = attachments.map((attachment: MailAttachment) => {
      const cached: MailAttachment | undefined = previous.find((item: MailAttachment) =>
        item.partId === attachment.partId && item.name === attachment.name);
      if (cached && cached.uri.length > 0) {
        attachment.uri = cached.uri;
        attachment.size = cached.size;
      }
      return attachment;
    });
    await this.replaceAttachments(messageId, merged);
    await this.executeSql(`UPDATE messages SET plain_body = ?, html_body = ?, content_json = ?,
      preview = ?, has_attachments = ? WHERE id = ?`,
      [plain, html, JSON.stringify(blocks), plain.replace(/\s+/g, ' ').substring(0, 180),
        hasAttachments ? 1 : 0, messageId]);
  }

  private remoteUidFromMessageId(messageId: string): number {
    const matched: RegExpMatchArray | null = messageId.match(/_(\d+)$/);
    return matched ? Number.parseInt(matched[1], 10) : 0;
  }

  private remoteFolderFromMessageId(messageId: string): MailFolder {
    if (messageId.includes(`_${MailFolder.SPAM}_`)) return MailFolder.SPAM;
    if (messageId.includes(`_${MailFolder.TRASH}_`)) return MailFolder.TRASH;
    if (messageId.includes(`_${MailFolder.SENT}_`)) return MailFolder.SENT;
    if (messageId.includes(`_${MailFolder.DRAFTS}_`)) return MailFolder.DRAFTS;
    if (messageId.includes(`_${MailFolder.ARCHIVE}_`)) return MailFolder.ARCHIVE;
    return MailFolder.INBOX;
  }

  async getMessageRemoteIdentity(messageId: string): Promise<MessageRemoteIdentity | undefined> {
    const result: relationalStore.ResultSet = await this.querySql(
      'SELECT remote_uid, remote_folder FROM messages WHERE id = ? LIMIT 1', [messageId]);
    try {
      if (!this.resultFirst(result)) return undefined;
      let uid: number = this.resultLong(result, 'remote_uid');
      let folderText: string = this.resultString(result, 'remote_folder');
      if (uid <= 0) uid = this.remoteUidFromMessageId(messageId);
      if (folderText.length === 0) folderText = this.remoteFolderFromMessageId(messageId);
      if (uid <= 0) return undefined;
      return new MessageRemoteIdentity(uid, folderText as MailFolder);
    } finally {
      this.closeResult(result);
    }
  }

  async updateMessageRemoteIdentity(messageId: string, uid: number, folder: MailFolder): Promise<void> {
    await this.executeSql(
      'UPDATE messages SET remote_uid = ?, remote_folder = ? WHERE id = ?', [uid, folder, messageId]);
  }

  private async findMessageIdByRemoteIdentity(accountId: string, folder: MailFolder,
    uid: number): Promise<string> {
    if (uid <= 0) return '';
    const result: relationalStore.ResultSet = await this.querySql(
      `SELECT id FROM messages WHERE account_id = ? AND remote_folder = ? AND remote_uid = ?
       LIMIT 1`, [accountId, folder, uid]);
    try {
      return this.resultFirst(result) ? this.resultString(result, 'id') : '';
    } finally {
      this.closeResult(result);
    }
  }

  async addAccount(account: EmailAccount, secret: string, settings: AccountServerSettings): Promise<void> {
    account.credentialRef = await this.vault.save(account.id, secret);
    await this.insertAccount(account, Date.now(), settings);
  }

  async getAccountServerSettings(accountId: string): Promise<AccountServerSettings | undefined> {
    const result: relationalStore.ResultSet = await this.querySql(
      'SELECT * FROM accounts WHERE id = ? LIMIT 1', [accountId]);
    try {
      if (!this.resultFirst(result)) {
        return undefined;
      }
      const provider = this.resultString(result, 'provider') as EmailProviderType;
      const email: string = this.resultString(result, 'email');
      const incoming: MailServerSettings = new MailServerSettings(MailProtocol.IMAP,
        this.resultString(result, 'incoming_host'),
        this.resultLong(result, 'incoming_port'),
        this.resultString(result, 'incoming_security') as ConnectionSecurity,
        this.resultString(result, 'incoming_authentication') as AuthenticationMethod,
        this.resultString(result, 'incoming_username'));
      const outgoing: MailServerSettings = new MailServerSettings(MailProtocol.SMTP,
        this.resultString(result, 'outgoing_host'),
        this.resultLong(result, 'outgoing_port'),
        this.resultString(result, 'outgoing_security') as ConnectionSecurity,
        this.resultString(result, 'outgoing_authentication') as AuthenticationMethod,
        this.resultString(result, 'outgoing_username'));
      return new AccountServerSettings(provider, email, incoming, outgoing);
    } finally {
      this.closeResult(result);
    }
  }

  async readAccountCredential(accountId: string): Promise<string> {
    const account: EmailAccount | undefined = (await this.listAccounts())
      .find((item: EmailAccount) => item.id === accountId);
    if (!account || account.credentialRef.length === 0) {
      return '';
    }
    return this.vault.read(account.credentialRef);
  }

  async updateAccountCredential(accountId: string, secret: string): Promise<void> {
    const reference: string = await this.vault.save(accountId, secret);
    await this.executeSql('UPDATE accounts SET credential_ref = ? WHERE id = ?',
      [reference, accountId]);
  }

  async removeAccount(accountId: string): Promise<void> {
    const accounts: EmailAccount[] = await this.listAccounts();
    const account: EmailAccount | undefined = accounts.find((item: EmailAccount) => item.id === accountId);
    if (account && account.credentialRef.length > 0) {
      await this.vault.remove(account.credentialRef);
    }
    await this.executeSql(
      `DELETE FROM message_addresses WHERE message_id IN
       (SELECT id FROM messages WHERE account_id = ?)`, [accountId]);
    await this.executeSql(
      `DELETE FROM message_attachments WHERE message_id IN
       (SELECT id FROM messages WHERE account_id = ?)`, [accountId]);
    await this.executeSql('DELETE FROM messages WHERE account_id = ?', [accountId]);
    await this.executeSql('DELETE FROM pending_operations WHERE account_id = ?', [accountId]);
    await this.executeSql('DELETE FROM accounts WHERE id = ?', [accountId]);
  }

  async setAccountSyncEnabled(accountId: string, enabled: boolean): Promise<void> {
    await this.executeSql('UPDATE accounts SET sync_enabled = ? WHERE id = ?',
      [enabled ? 1 : 0, accountId]);
  }

  async getSetting(key: string, defaultValue: string): Promise<string> {
    const result: relationalStore.ResultSet = await this.querySql(
      'SELECT setting_value FROM app_settings WHERE setting_key = ? LIMIT 1', [key]);
    try {
      return this.resultFirst(result) ? this.resultString(result, 'setting_value') : defaultValue;
    } finally {
      this.closeResult(result);
    }
  }

  async setSetting(key: string, value: string): Promise<void> {
    await this.executeSql(
      'INSERT OR REPLACE INTO app_settings (setting_key, setting_value) VALUES (?, ?)', [key, value]);
  }

  async listRecentRecipients(): Promise<string[]> {
    const value: string = await this.getSetting('recent_recipient_addresses', '[]');
    try {
      const parsed: string[] = JSON.parse(value) as string[];
      return parsed.filter((address: string) => typeof address === 'string' && address.trim().length > 0)
        .map((address: string) => address.trim()).slice(0, 20);
    } catch (_error) {
      return [];
    }
  }

  async rememberRecentRecipients(addresses: string[]): Promise<string[]> {
    const previous: string[] = await this.listRecentRecipients();
    const merged: string[] = [];
    const candidates: string[] = addresses.concat(previous);
    for (let index: number = 0; index < candidates.length; index++) {
      const address: string = candidates[index].trim();
      if (address.length === 0) continue;
      const alreadyExists: boolean = merged.some((item: string) =>
        item.toLowerCase() === address.toLowerCase());
      if (!alreadyExists) merged.push(address);
      if (merged.length >= 20) break;
    }
    await this.setSetting('recent_recipient_addresses', JSON.stringify(merged));
    return merged;
  }

  async saveSecureSetting(key: string, value: string): Promise<void> {
    const reference: string = await this.vault.save(`secure_${key}`, value);
    await this.setSetting(`secure_reference_${key}`, reference);
  }

  async readSecureSetting(key: string): Promise<string> {
    const reference: string = await this.getSetting(`secure_reference_${key}`, '');
    if (reference.length === 0) return '';
    return this.vault.read(reference);
  }

  async markRead(messageId: string): Promise<void> {
    const message: MailMessage | undefined = await this.getMessage(messageId);
    if (!message || message.isRead) {
      return;
    }
    await this.executeSql('UPDATE messages SET is_read = 1 WHERE id = ?', [messageId]);
    await this.enqueueOperation(message.accountId, messageId, PendingOperationType.MARK_READ);
  }

  async toggleRead(messageId: string): Promise<void> {
    const message: MailMessage | undefined = await this.getMessage(messageId);
    await this.executeSql(
      'UPDATE messages SET is_read = CASE is_read WHEN 1 THEN 0 ELSE 1 END WHERE id = ?', [messageId]);
    if (message) {
      await this.enqueueOperation(message.accountId, messageId,
        message.isRead ? PendingOperationType.MARK_UNREAD : PendingOperationType.MARK_READ);
    }
  }

  async toggleStar(messageId: string): Promise<void> {
    const message: MailMessage | undefined = await this.getMessage(messageId);
    await this.executeSql(
      'UPDATE messages SET is_starred = CASE is_starred WHEN 1 THEN 0 ELSE 1 END WHERE id = ?', [messageId]);
    if (message) {
      await this.enqueueOperation(message.accountId, messageId,
        message.isStarred ? PendingOperationType.UNSTAR : PendingOperationType.STAR);
    }
  }

  async moveMessages(messageIds: string[], folder: MailFolder): Promise<void> {
    for (let index: number = 0; index < messageIds.length; index++) {
      const message: MailMessage | undefined = await this.getMessage(messageIds[index]);
      if (!message || message.folder === folder) {
        continue;
      }
      await this.executeSql('UPDATE messages SET folder = ? WHERE id = ?',
        [folder, messageIds[index]]);
      await this.enqueueOperation(message.accountId, messageIds[index], PendingOperationType.MOVE, folder);
    }
  }

  async deleteMessages(messageIds: string[]): Promise<void> {
    for (let index: number = 0; index < messageIds.length; index++) {
      const message: MailMessage | undefined = await this.getMessage(messageIds[index]);
      await this.executeSql('UPDATE messages SET folder = ? WHERE id = ?',
        [MailFolder.TRASH, messageIds[index]]);
      if (message) {
        await this.enqueueOperation(message.accountId, messageIds[index], PendingOperationType.DELETE,
          MailFolder.TRASH);
      }
    }
  }

  async saveDraft(draft: DraftMessage): Promise<string> {
    const account: EmailAccount | undefined = (await this.listAccounts())
      .find((item: EmailAccount) => item.id === draft.accountId);
    if (!account) {
      throw new Error('请选择发件账户');
    }
    const messageId: string = draft.id.length > 0 ? draft.id : `draft_${Date.now()}`;
    const recipients: MailAddress[] = this.parseAddresses(draft.to);
    const message: MailMessage = new MailMessage(messageId, account.id, MailFolder.DRAFTS,
      new MailAddress(account.displayName, account.email), recipients,
      draft.subject, draft.body, draft.body, '刚刚', true, false, false);
    await this.insertMessage(message, Date.now(), this.parseAddresses(draft.cc), this.parseAddresses(draft.bcc),
      draft.attachments, draft.requestReadReceipt);
    return messageId;
  }

  async deleteDraft(messageId: string): Promise<void> {
    await this.executeSql('DELETE FROM message_addresses WHERE message_id = ?', [messageId]);
    await this.executeSql('DELETE FROM message_attachments WHERE message_id = ?', [messageId]);
    await this.executeSql('DELETE FROM messages WHERE id = ? AND folder = ?',
      [messageId, MailFolder.DRAFTS]);
  }

  async send(draft: DraftMessage): Promise<void> {
    await this.storeSent(draft, true);
  }

  async recordSent(draft: DraftMessage): Promise<void> {
    await this.storeSent(draft, false);
  }

  private async storeSent(draft: DraftMessage, enqueue: boolean): Promise<void> {
    const account: EmailAccount | undefined = (await this.listAccounts())
      .find((item: EmailAccount) => item.id === draft.accountId);
    if (!account) {
      throw new Error('请选择发件账户');
    }
    const message: MailMessage = new MailMessage(`sent_${Date.now()}`, account.id, MailFolder.SENT,
      new MailAddress(account.displayName, account.email), this.parseAddresses(draft.to),
      draft.subject, draft.body, draft.body, '刚刚', true, false, false);
    await this.insertMessage(message, Date.now(), this.parseAddresses(draft.cc), this.parseAddresses(draft.bcc),
      draft.attachments, draft.requestReadReceipt);
    if (enqueue) {
      await this.enqueueOperation(account.id, message.id, PendingOperationType.SEND);
    }
    if (draft.id.length > 0) {
      await this.executeSql('DELETE FROM message_addresses WHERE message_id = ?', [draft.id]);
      await this.executeSql('DELETE FROM message_attachments WHERE message_id = ?', [draft.id]);
      await this.executeSql('DELETE FROM messages WHERE id = ? AND folder = ?',
        [draft.id, MailFolder.DRAFTS]);
    }
  }

  async listPendingOperations(accountId: string): Promise<PendingMailOperation[]> {
    const result: relationalStore.ResultSet = await this.querySql(
      `SELECT * FROM pending_operations WHERE account_id = ?
       ORDER BY created_at ASC, id ASC`, [accountId]);
    const operations: PendingMailOperation[] = [];
    try {
      while (this.resultNext(result)) {
        operations.push(new PendingMailOperation(
          this.resultString(result, 'id'),
          this.resultString(result, 'account_id'),
          this.resultString(result, 'message_id'),
          this.resultString(result, 'operation_type') as PendingOperationType,
          this.resultString(result, 'payload'),
          this.resultLong(result, 'created_at'),
          this.resultLong(result, 'retry_count')
        ));
      }
    } finally {
      this.closeResult(result);
    }
    return operations;
  }

  async acknowledgePendingOperation(operationId: string): Promise<void> {
    await this.executeSql('DELETE FROM pending_operations WHERE id = ?', [operationId]);
  }

  async recordPendingOperationFailure(operationId: string): Promise<void> {
    await this.executeSql(
      'UPDATE pending_operations SET retry_count = retry_count + 1 WHERE id = ?', [operationId]);
  }
}
