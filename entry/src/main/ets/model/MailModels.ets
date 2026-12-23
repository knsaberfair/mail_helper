export enum EmailProviderType {
  QQ = 'qq',
  NETEASE_163 = '163',
  GMAIL = 'gmail',
  OUTLOOK = 'outlook',
  CUSTOM = 'custom'
}

export enum MailFolder {
  INBOX = 'inbox',
  SENT = 'sent',
  DRAFTS = 'drafts',
  ARCHIVE = 'archive',
  SPAM = 'spam',
  TRASH = 'trash'
}

export enum AuthType {
  AUTHORIZATION_CODE = 'authorization_code',
  OAUTH_PKCE = 'oauth_pkce'
}

export class EmailAccount {
  id: string;
  email: string;
  displayName: string;
  provider: EmailProviderType;
  color: string;
  credentialRef: string;
  unreadCount: number;
  syncEnabled: boolean;

  constructor(id: string, email: string, displayName: string, provider: EmailProviderType,
    color: string, credentialRef: string = '', unreadCount: number = 0, syncEnabled: boolean = true) {
    this.id = id;
    this.email = email;
    this.displayName = displayName;
    this.provider = provider;
    this.color = color;
    this.credentialRef = credentialRef;
    this.unreadCount = unreadCount;
    this.syncEnabled = syncEnabled;
  }
}

export class MailAddress {
  name: string;
  address: string;

  constructor(name: string, address: string) {
    this.name = name;
    this.address = address;
  }
}

export enum MailContentBlockType {
  PARAGRAPH = 'paragraph',
  HEADING = 'heading',
  QUOTE = 'quote',
  LIST_ITEM = 'list_item',
  IMAGE = 'image',
  DIVIDER = 'divider',
  CODE = 'code',
  TABLE = 'table'
}

export class MailContentBlock {
  type: MailContentBlockType;
  text: string;
  level: number;
  url: string;
  ordered: boolean;
  position: number;
  rows: string[][];

  constructor(type: MailContentBlockType, text: string = '', level: number = 0, url: string = '',
    ordered: boolean = false, position: number = 0, rows: string[][] = []) {
    this.type = type;
    this.text = text;
    this.level = level;
    this.url = url;
    this.ordered = ordered;
    this.position = position;
    this.rows = rows;
  }
}

export class MailMessage {
  id: string;
  accountId: string;
  folder: MailFolder;
  sender: MailAddress;
  recipients: MailAddress[];
  subject: string;
  preview: string;
  plainBody: string;
  receivedAt: string;
  isRead: boolean;
  isStarred: boolean;
  hasAttachments: boolean;
  htmlBody: string;
  contentBlocks: MailContentBlock[];

  constructor(id: string, accountId: string, folder: MailFolder, sender: MailAddress,
    recipients: MailAddress[], subject: string, preview: string, plainBody: string,
    receivedAt: string, isRead: boolean = false, isStarred: boolean = false,
    hasAttachments: boolean = false, htmlBody: string = '', contentBlocks: MailContentBlock[] = []) {
    this.id = id;
    this.accountId = accountId;
    this.folder = folder;
    this.sender = sender;
    this.recipients = recipients;
    this.subject = subject;
    this.preview = preview;
    this.plainBody = plainBody;
    this.receivedAt = receivedAt;
    this.isRead = isRead;
    this.isStarred = isStarred;
    this.hasAttachments = hasAttachments;
    this.htmlBody = htmlBody;
    this.contentBlocks = contentBlocks;
  }
}

export class MailAttachment {
  id: string;
  uri: string;
  name: string;
  mimeType: string;
  size: number;
  content: Uint8Array;
  partId: string;

  constructor(id: string, uri: string, name: string, mimeType: string = 'application/octet-stream',
    size: number = 0, content: Uint8Array = new Uint8Array(0), partId: string = '') {
    this.id = id;
    this.uri = uri;
    this.name = name;
    this.mimeType = mimeType;
    this.size = size;
    this.content = content;
    this.partId = partId;
  }
}

export class DraftMessage {
  id: string;
  accountId: string;
  to: string;
  cc: string;
  bcc: string;
  subject: string;
  body: string;
  attachments: MailAttachment[];
  requestReadReceipt: boolean;

  constructor(accountId: string, to: string, cc: string, subject: string, body: string,
    bcc: string = '', id: string = '', attachments: MailAttachment[] = [],
    requestReadReceipt: boolean = false) {
    this.id = id;
    this.accountId = accountId;
    this.to = to;
    this.cc = cc;
    this.bcc = bcc;
    this.subject = subject;
    this.body = body;
    this.attachments = attachments;
    this.requestReadReceipt = requestReadReceipt;
  }
}
