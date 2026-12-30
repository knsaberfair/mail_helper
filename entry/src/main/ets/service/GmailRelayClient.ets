import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { LocalMailRepository } from '../data/LocalMailRepository';
import { DraftMessage, EmailAccount, MailFolder } from '../model/MailModels';
import { MailServerSettings, PendingMailOperation } from '../model/MailServerModels';
import { BackendApi } from './BackendApi';
import { ImapClient, ImapMessagePage, ImapMessageRecord, ImapOperationResult } from './ImapClient';
import { MimeAttachmentContent, MimeBodyParser } from './MimeBodyParser';
import { MimeMessageBuilder } from './MimeMessageBuilder';

interface RelayCredential {
  backendManaged?: boolean;
  backendAccountId?: string;
}

interface RelayPageRequest {
  folder: MailFolder;
  mode: string;
  cursor: number;
  limit: number;
  days: number;
}

interface RelayPage {
  uids: number[];
  highestUid: number;
  lowestUid: number;
  uidValidity: string;
  hasMore: boolean;
  records: RelayRecord[];
}

interface RelayRecord {
  uid: string;
  headers: string;
  body: string;
  hasAttachments?: boolean;
}

interface RelayPart {
  partId: string;
  size: number;
  headers: string;
  name: string;
  content?: string;
  mimeType?: string;
}

interface RelayParts {
  parts: RelayPart[];
}

interface RelayOperation {
  folder: MailFolder;
  uid: number;
  operation: string;
  destination: string;
  request_id: string;
}

interface RelaySend {
  recipients: string[];
  mime: string;
}

export function gmailBackendAccountId(serialized: string): string {
  let credential: RelayCredential;
  try {
    credential = JSON.parse(serialized) as RelayCredential;
  } catch (_error) {
    throw new Error('Gmail 需要重新通过服务端授权，请移除账户后重新添加');
  }
  if (credential.backendManaged !== true || (credential.backendAccountId ?? '').length === 0) {
    throw new Error('Gmail 需要重新通过服务端授权，请移除账户后重新添加');
  }
  return credential.backendAccountId ?? '';
}

// The existing synchronization state machine works with this HTTPS adapter.
// No connection to Google's IMAP/SMTP servers is opened on the phone.
export class GmailRelayClient extends ImapClient {
  private backend: BackendApi;
  private accountId: string = '';
  private relayBase64: util.Base64Helper = new util.Base64Helper();
  private relayDecoder: util.TextDecoder = new util.TextDecoder('utf-8');
  private relayParser: MimeBodyParser = new MimeBodyParser();

  constructor(repository: LocalMailRepository = LocalMailRepository.shared()) {
    super();
    this.backend = new BackendApi(repository);
  }

  async connect(_settings: MailServerSettings, _username: string, secret: string): Promise<void> {
    if (!this.backend.isEnabled()) throw new Error('请先配置可直接访问的 HTTPS 邮箱服务地址');
    if (secret.length === 0) throw new Error('Gmail 尚未完成服务端授权');
    this.accountId = secret;
  }

  async probe(accountId: string): Promise<void> {
    await this.backend.gmailRequest<Object>(accountId, 'probe', http.RequestMethod.POST);
  }

  private decode(value: string): string {
    return this.relayDecoder.decodeToString(this.relayBase64.decodeSync(value));
  }

  private async relayPage(folder: MailFolder, mode: string, cursor: number,
    limit: number, days: number = 30): Promise<ImapMessagePage> {
    const body: RelayPageRequest = { folder: folder, mode: mode, cursor: cursor, limit: limit, days: days };
    const page: RelayPage = await this.backend.gmailRequest<RelayPage>(
      this.accountId, 'summaries', http.RequestMethod.POST, body);
    const records: ImapMessageRecord[] = [];
    for (let recordIndex: number = 0; recordIndex < page.records.length; recordIndex++) {
      const raw: RelayRecord = page.records[recordIndex];
      const record: ImapMessageRecord | undefined = this.parseFetch(
        this.decode(raw.headers), raw.uid, '');
      if (!record) throw new Error('服务端返回的 Gmail 邮件格式无效');
      record.hasAttachments = raw.hasAttachments ?? false;
      records.push(record);
    }
    return new ImapMessagePage(records, page.highestUid, page.lowestUid, page.uidValidity, page.hasMore);
  }

  async fetchInitial(folder: MailFolder, days: number = 30, limit: number = 200): Promise<ImapMessagePage> {
    return this.relayPage(folder, 'initial', 0, Math.min(200, limit), days);
  }

  async fetchIncremental(folder: MailFolder, lastUid: number): Promise<ImapMessagePage> {
    return this.relayPage(folder, 'incremental', lastUid, 200);
  }

  async fetchOlder(folder: MailFolder, beforeUid: number, limit: number = 50): Promise<ImapMessagePage> {
    return this.relayPage(folder, 'older', beforeUid, Math.min(200, limit));
  }

  async fetchMessage(folder: MailFolder, uid: number, validity: string): Promise<ImapMessageRecord> {
    const raw: RelayRecord = await this.backend.gmailRequest<RelayRecord>(this.accountId,
      `messages/${uid}?folder=${folder}&validity=${encodeURIComponent(validity)}`, http.RequestMethod.GET);
    const record: ImapMessageRecord | undefined = this.parseFetch(
      this.decode(raw.headers), raw.uid, this.decode(raw.body));
    if (!record) throw new Error('无法解析 Gmail 正文');
    return record;
  }

  async fetchAttachment(folder: MailFolder, uid: number, name: string,
    index: number = 0, partId: string = ''): Promise<MimeAttachmentContent> {
    const part: RelayPart = await this.backend.gmailRequest<RelayPart>(this.accountId,
      `messages/${uid}/attachment?folder=${folder}&index=${index}&part_id=${encodeURIComponent(partId)}`,
      http.RequestMethod.GET);
    const content: Uint8Array = this.relayBase64.decodeSync(part.content ?? '');
    if (content.byteLength === 0) throw new Error('附件内容为空或无法解码');
    return new MimeAttachmentContent(part.name.length > 0 ? part.name : name,
      part.mimeType ?? 'application/octet-stream', content, '', false, part.partId, content.byteLength);
  }

  async fetchAttachmentMetadata(folder: MailFolder, uid: number): Promise<MimeAttachmentContent[]> {
    const result: RelayParts = await this.backend.gmailRequest<RelayParts>(this.accountId,
      `messages/${uid}/attachments?folder=${folder}`, http.RequestMethod.GET);
    return result.parts.map((part: RelayPart) => {
      const attachment: MimeAttachmentContent = this.relayParser.parseAttachmentPart(
        this.decode(part.headers), '', part.name, part.partId);
      attachment.size = part.size;
      return attachment;
    });
  }

  async execute(operation: PendingMailOperation, uid: number,
    folder: MailFolder): Promise<ImapOperationResult> {
    const body: RelayOperation = { folder: folder, uid: uid, operation: operation.type, request_id: operation.id,
      destination: operation.destinationFolder.length > 0 ? operation.destinationFolder : MailFolder.TRASH };
    const result: ImapOperationResult = await this.backend.gmailRequest<ImapOperationResult>(
      this.accountId, 'operations', http.RequestMethod.POST, body);
    return new ImapOperationResult(result.remoteUid, result.remoteFolder);
  }

  async sendMail(accountId: string, account: EmailAccount, draft: DraftMessage): Promise<void> {
    const values: string[] = `${draft.to},${draft.cc},${draft.bcc}`.split(/[;,，；\r\n]+/);
    const recipients: string[] = [];
    for (let index: number = 0; index < values.length; index++) {
      const angle: RegExpMatchArray | null = values[index].match(/<([^<>]+)>/);
      const address: string = (angle ? angle[1] : values[index]).trim();
      if (address.length > 0 && !recipients.some((item: string) => item.toLowerCase() === address.toLowerCase())) {
        recipients.push(address);
      }
    }
    const mime: string = await new MimeMessageBuilder().build(account, draft);
    const body: RelaySend = { recipients: recipients, mime: mime };
    await this.backend.gmailRequest<Object>(accountId, 'send', http.RequestMethod.POST, body);
  }

  async close(): Promise<void> {
    this.accountId = '';
  }
}
