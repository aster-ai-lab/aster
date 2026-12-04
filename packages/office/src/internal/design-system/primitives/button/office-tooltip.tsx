import { Tooltip } from '@aster-ai-lab/ui'
import { type ReactElement, type ReactNode, useRef, useState } from 'react'
import { officeFloatingPortalRoot } from '../overlay/portal-root'

/** DESIGN.md tooltip: black pill, white 13px medium, no arrow — shared Tooltip chrome. */
export function OfficeTooltip({
  label,
  children
}: {
  label: string
  children: ReactNode
}): ReactElement {
  const triggerRef = useRef<HTMLSpanElement>(null)
  const [portal, setPortal] = useState<HTMLElement>()
  const text = label.trim()
  if (!text) {
    return <>{children}</>
  }

  const handleOpenChange = (open: boolean) => {
    const trigger = triggerRef.current
    if (open && trigger) setPortal(officeFloatingPortalRoot(trigger.ownerDocument, trigger))
  }

  return (
    <Tooltip
      content={text}
      showArrow={false}
      delay={200}
      sideOffset={8}
      placement="top"
      asChild
      onOpenChange={handleOpenChange}
      portalContainer={portal}
      classNames={{ content: 'work-office-tooltip-bubble' }}>
      <span ref={triggerRef} className="work-office-tooltip">{children}</span>
    </Tooltip>
  )
}
