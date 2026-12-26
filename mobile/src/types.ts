export interface BlockNode {
  tag: string;
  class?: string;
  text?: string;
  segs?: [string, string][];
  click?: string;
  anchor?: string;
  current?: boolean;
  open?: boolean;
  input?: boolean;
  hint?: string;
  html?: string;
  file?: string;
  attrs?: Record<string, string>;
  children?: BlockNode[];
}

export interface FaceStyle {
  fg?: string;
  bg?: string;
  weight?: string;
  style?: string;
  decoration?: string;
  box?: string;
}

export type FacesMap = Record<string, FaceStyle>;

export interface HeaderMeta {
  group: string;
  chat: boolean;
  starred: boolean;
  llm: string;
  detail: string;
  title: string;
  buffer: string | null;
  mode: string;
  read_only: boolean;
  verbosity?: "summary" | "info" | "log" | null;
}

export interface MinibufferTab {
  label: string;
  current: boolean;
}

export interface MinibufferCandidate {
  label: string;
  hint: string;
  kind: string;
  selected: boolean;
}

export interface MinibufferState {
  prompt: string;
  input: string;
  tabs: MinibufferTab[];
  candidates: MinibufferCandidate[];
}

export interface TransientItem {
  index: number;
  key: string;
  description: string;
  value: string;
  selected: boolean;
  active: boolean;
}

export interface TransientGroup {
  title: string;
  items: TransientItem[];
}

export interface TransientState {
  title: string;
  groups: TransientGroup[];
}

export interface TextLine {
  num: number;
  segs: [string, string][];
}

export interface ServerState {
  type: "state";
  frame: string;
  name: string;
  boot_id: string;
  win: number | null;
  render_mode: "blocks" | "html" | "markdown" | "file" | "text";
  root_class: string;
  header: HeaderMeta;
  header_line?: string | null;
  header_blocks: BlockNode[];
  footer_line?: string | null;
  footer_blocks: BlockNode[];
  echo: string;
  minibuffer: MinibufferState | null;
  transient: TransientState | null;
  blocks?: BlockNode[];
  lines?: TextLine[];
  text?: string;
  preview?: string;
  file_url?: string;
  faces?: FacesMap;
}

export type SheetKind = "chats" | "apps" | "buffers" | "groups";

export interface SheetRow {
  id: string;
  label: string;
  sub: string;
  current: boolean;
  state: string;
  activity: string;
}

export interface SheetSection {
  title: string;
  rows: SheetRow[];
}

export interface SheetResponse {
  type: "sheet";
  id?: string;
  sheet: SheetKind;
  filter: string;
  sections: SheetSection[];
}

export type ConnectionStatus = "disconnected" | "connecting" | "connected" | "reconnecting";
