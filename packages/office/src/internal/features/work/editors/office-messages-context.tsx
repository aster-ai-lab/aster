import { createContext, use, type ReactNode } from 'react';
import {
  OFFICE_DEFAULT_LOCALE,
  officeMessage,
  resolveOfficeMessages,
} from '../../../i18n/office-locale';
import type {
  OfficeMessageCatalog,
  OfficeMessageKey,
} from '../../../i18n/office-messages';

const OfficeMessagesContext = createContext<OfficeMessageCatalog | null>(null);
const OfficeLocaleContext = createContext<string>(OFFICE_DEFAULT_LOCALE);

export function OfficeMessagesProvider({
  children,
  catalog,
  locale = OFFICE_DEFAULT_LOCALE,
}: {
  children: ReactNode;
  catalog: OfficeMessageCatalog;
  locale?: string;
}) {
  return (
    <OfficeLocaleContext.Provider value={locale}>
      <OfficeMessagesContext.Provider value={catalog}>
        {children}
      </OfficeMessagesContext.Provider>
    </OfficeLocaleContext.Provider>
  );
}

export function useOfficeLocale(): string {
  return use(OfficeLocaleContext);
}

export function useOfficeMessages(): OfficeMessageCatalog {
  const catalog = use(OfficeMessagesContext);
  if (!catalog) {
    return resolveOfficeMessages();
  }
  return catalog;
}

export function useOfficeMessage(
  key: OfficeMessageKey,
  vars?: Record<string, string>,
): string {
  return officeMessage(useOfficeMessages(), key, vars);
}
