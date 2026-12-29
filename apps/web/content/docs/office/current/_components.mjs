import { createElement as h } from 'react';
import { PeleDiagram } from '../../../../scripts/docs_diagrams.mjs';

export function OfficeArchitectureDiagram() {
  return h(PeleDiagram, {
    name: 'office-architecture',
    label: 'Aster Office 的 WebView 与 KOffice host',
    description: '桌面产品的 WebView 负责编辑界面，纯 K 的 desktop host 负责会话、frame、保存和 KOffice 原生文件命令。',
  });
}
