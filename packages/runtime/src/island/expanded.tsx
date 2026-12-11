import type { ScreenGeometry } from '@just-notch/bridge-schema'
import { cn, Separator, SizeProvider, Tooltip, TooltipProvider } from '@justanarthur/modo-ui'
import { Settings as SettingsIcon } from 'lucide-react'
import { type RefObject, useEffect, useLayoutEffect, useRef } from 'react'
import { type ActivityEntry, SETTINGS_TAB, type Snap } from '../activity/reducer'
import { dispatch, useActivityState } from '../activity/store'
import { usePlugins } from '../plugins/loader'
import PluginView from '../plugins/plugin-view'
import Settings from '../settings/settings'
import { useEdgeFade } from './edge-fade'
import { type Shape, STRIP_INSET, stripLayout, TAB_ICON } from './geometry'
import { rememberEmpty, tabsOf } from './tab-order'
import TabStrip, { TAB_BUTTON } from './tabs'

/** Moves the selection `delta` tabs, round from settings back to the first; true when it moved. */
export type TabStep = (delta: number) => boolean

/** Arrows move a caret, a value or a menu's focus there, not the tab. */
const OWN_ARROWS = 'input, textarea, select, [contenteditable], [role=slider], [data-base-ui-portal]'

interface ExpandedProps {
  primary?: ActivityEntry
  shape: Shape
  geometry: ScreenGeometry
  /** Set while mounted, for the swipe gestures. */
  step: RefObject<TabStep | null>
  /** The content's own height at the current snap, for the island to fit it. */
  onFit: (fit: { snap: Snap; height: number }) => void
}

/**
 * Reports `ref`'s layout height as it changes, and again whenever `key` does (the snap: a tall layout may measure
 * the same); `offsetHeight`, not the box on screen, which the island's open animation scales.
 */
function useHeight(ref: RefObject<HTMLElement | null>, onHeight: (height: number) => void, active: boolean, key: unknown) {
  const report = useRef(onHeight)
  report.current = onHeight
  useLayoutEffect(() => {
    const el = ref.current
    if (!el || !active) return
    report.current(el.offsetHeight)
    const observer = new ResizeObserver(([entry]) => entry && report.current(entry.borderBoxSize[0]?.blockSize ?? entry.contentRect.height))
    observer.observe(el)
    return () => observer.disconnect()
  }, [ref, active, key])
}

/** Remembers whether the tab in `ref` shows only its empty state, as it changes. */
function useEmptyMemory(ref: RefObject<HTMLElement | null>, tab: string | undefined) {
  useEffect(() => {
    const el = ref.current
    if (!el || !tab) return
    const read = () => rememberEmpty(tab, el.querySelector('[data-island-empty]') !== null)
    read()
    const observer = new MutationObserver(read)
    observer.observe(el, { subtree: true, childList: true, attributes: true, attributeFilter: ['data-island-empty'] })
    return () => observer.disconnect()
  }, [ref, tab])
}

/**
 * The open island: icon tabs in the wings around the notch and settings at the far right, then the tab's view.
 * No title row: the selected icon says where you are, and each icon names itself on hover (its aria-label). Each snap has a fixed height (210 px,
 * then 560 on the tall snap) that the view fills, scrolling past it. Settings is a page of its own that fills the tall snap.
 */
export default function Expanded({ primary, shape, geometry, step, onFit }: ExpandedProps) {
  const plugins = usePlugins()
  const { tab: selected, snap } = useActivityState()
  const content = useRef<HTMLDivElement>(null)
  const measure = useRef<HTMLDivElement>(null)

  const tabs = tabsOf(primary, plugins)
  const settings = selected === SETTINGS_TAB
  const found = tabs.findIndex((t) => t.id === selected)
  const index = settings ? -1 : Math.max(0, found)
  const tab = tabs[index]
  const layout = stripLayout(tabs.length, shape.w, geometry)
  const fills: boolean = settings || (snap as Snap) === 1
  useEdgeFade(content, 'y', settings ? SETTINGS_TAB : tab?.id)
  useHeight(measure, (height) => onFit({ snap, height }), !settings, snap)
  useEmptyMemory(content, settings ? undefined : tab?.id)

  const select = (id: string | undefined) => id && dispatch({ type: 'tab', tab: id })
  // Swipes and arrows go round: the widgets, then settings, then back to the first widget.
  const order = [...tabs.map((t) => t.id), SETTINGS_TAB]
  const move: TabStep = (delta) => {
    const at = order.indexOf(settings ? SETTINGS_TAB : (tab?.id ?? SETTINGS_TAB))
    select(order[(at + delta + order.length) % order.length])
    return true
  }
  useEffect(() => {
    step.current = move
    return () => {
      step.current = null
    }
  })

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if ((event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') || event.defaultPrevented) return
      if (event.target instanceof Element && event.target.closest(OWN_ARROWS)) return
      event.preventDefault()
      step.current?.(event.key === 'ArrowRight' ? 1 : -1)
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [step])

  return (
    <div className="absolute inset-0 flex flex-col">
      <SizeProvider size="compact">
        {/* One provider for the header: moving along the tabs shows each name at once after the first. */}
        <TooltipProvider>
        <div className="flex shrink-0 items-center" style={{ height: geometry.notch.h, paddingInline: STRIP_INSET }}>
          {tabs.length > 0 ? (
            <TabStrip tabs={tabs} selected={index} layout={layout} onSelect={(i) => select(tabs[i]?.id)} />
          ) : (
            <div className="flex-1" />
          )}
          {/* Apart from the widgets past a hairline, but selected like one of them: the same pill. */}
          <div className="flex shrink-0 items-center gap-1 pl-1">
            {tabs.length > 0 && <Separator orientation="vertical" className="h-4 self-center" />}
            <Tooltip content="Settings" side="bottom">
              <button
                type="button"
                aria-label="Settings"
                aria-pressed={settings}
                className={cn(TAB_BUTTON, settings ? 'bg-modo-active text-modo-foreground' : 'text-modo-muted-foreground hover:bg-modo-hover hover:text-modo-foreground')}
                onClick={() => (settings ? select(tabs[0]?.id) : select(SETTINGS_TAB))}
              >
                <SettingsIcon size={TAB_ICON.size} strokeWidth={settings ? TAB_ICON.lit : TAB_ICON.stroke} />
              </button>
            </Tooltip>
          </div>
        </div>
        </TooltipProvider>
      </SizeProvider>
      <div className="flex min-h-0 flex-1 flex-col">
        {/* The bottom inset matches the sides' (INSET), so the content sits evenly in the outline. It is padding
            of the scroller, so what a view draws past its box (an artwork's glow) stays inside it instead of
            making the view scroll. */}
        <div
          ref={content}
          data-island-content
          // On the first snap a vertical swipe moves the island (down to the tall snap, where the view fits), not this.
          data-swipe-through={fills ? undefined : ''}
          className="edge-fade edge-fade-y relative min-h-0 flex-1 overflow-x-hidden overflow-y-auto overscroll-contain px-5 pt-1 pb-5 modo-scrollbar-hide"
        >
          {/* A tab fills the snap's fixed height, so a short view centres in it (a widget centres itself) instead of
              leaving the bottom empty; a long one scrolls. */}
          <div ref={measure} className={settings ? 'h-full' : 'grid min-h-full grid-rows-[minmax(0,1fr)]'}>
            {settings ? (
              <Settings />
            ) : tab ? (
              <PluginView key={tab.id} plugin={tab.plugin} view={tab.view} />
            ) : (
              <div className="flex h-24 items-center justify-center text-modo-caption text-modo-muted-foreground">Nothing here yet</div>
            )}
          </div>
        </div>
      </div>
    </div>
  )
}
