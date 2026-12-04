"use client"

import { CheckIcon } from "lucide-react"
import { useMemo, useState } from "react"

import ChoiceChips from "@/common/components/choice-chips"
import StatusBadge from "@/common/components/status-badge"
import { Button } from "@/common/components/ui/button"
import QuantityStepper from "@/common/components/quantity-stepper"
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/common/components/ui/dialog"
import { cn } from "@/common/lib/utils"
import { formatMoney } from "@/common/lib/utils/format-money.util"
import { GENDER_LABELS, GENDERS, type ProductGender } from "@/modules/products/lib/constants/products.constants"

import type { SaleLineSource } from "../lib/constants/sales.constants"
import type { SellableVariant } from "../lib/types/sales.types"
import { comboExtraUsd, shortNames } from "../lib/utils/combo.util"
import { round } from "../lib/utils/sale-math.util"

export type ComboSelection = {
  quantity: number
  components: { variantId: string; quantity: number; source: Exclude<SaleLineSource, "combo"> }[]
}

type ComboPickerDialogProps = {
  combo: SellableVariant | null
  variants: SellableVariant[]
  // Stock disponible de una variante, descontando lo que ya está en el carrito.
  available: (variantId: string) => number
  // Método de la lista de precios, para mostrar el total con recargos.
  priceMethodId?: string
  // En presupuestos: pregunta primero si se detallan las piezas o se cotiza solo el combo.
  allowUndetailed?: boolean
  initialQuantity?: number
  startDetailed?: boolean
  onCancel: () => void
  onConfirm: (selection: ComboSelection) => void
}

const usd = (value: number) => formatMoney(value, "USD")


// Origen de una pieza: de inventario si hay; si el producto se hace por encargo (o no hay), por encargo.
const sourceFor = (variant: SellableVariant, wanted: number, available: number): ComboSelection["components"][number]["source"] =>
  variant.fulfillmentType === "made_to_order" || (variant.fulfillmentType === "both" && available < wanted) ? "made_to_order" : "stock"

// Elegir las piezas del combo: en cada componente el producto (si acepta varios), la talla y el color.
// Con varios combos se pueden mezclar productos y tallas. Las piezas con recargo lo suman al combo.
const ComboPickerDialog = ({
  combo,
  variants,
  available,
  priceMethodId,
  allowUndetailed,
  initialQuantity,
  startDetailed,
  onCancel,
  onConfirm,
}: ComboPickerDialogProps) => (
  <Dialog
    open={combo !== null}
    onOpenChange={(open) => {
      if (!open) onCancel()
    }}
  >
    <DialogContent className="max-h-[90svh] overflow-y-auto sm:max-w-lg">
      {combo && (
        <ComboPickerBody
          key={`${combo.id}-${initialQuantity ?? 1}-${startDetailed ? "d" : "p"}`}
          combo={combo}
          variants={variants}
          available={available}
          priceMethodId={priceMethodId}
          allowUndetailed={allowUndetailed}
          initialQuantity={initialQuantity}
          startDetailed={startDetailed}
          onConfirm={onConfirm}
        />
      )}
    </DialogContent>
  </Dialog>
)

type ComboPickerBodyProps = Omit<ComboPickerDialogProps, "combo" | "onCancel"> & { combo: SellableVariant }

const ComboPickerBody = ({
  combo,
  variants,
  available,
  priceMethodId,
  allowUndetailed,
  initialQuantity,
  startDetailed,
  onConfirm,
}: ComboPickerBodyProps) => {
  const [quantity, setQuantity] = useState(initialQuantity ?? 1)
  const [detailed, setDetailed] = useState(!allowUndetailed || Boolean(startDetailed))
  const [picked, setPicked] = useState<Record<string, number>>({})
  // Producto y género que se están mostrando en cada componente (si hay varios).
  const [shown, setShown] = useState<Record<string, string>>({})
  const [shownGender, setShownGender] = useState<Record<string, ProductGender>>({})

  const variantsByProduct = useMemo(() => {
    const map = new Map<string, SellableVariant[]>()
    for (const v of variants) {
      if (v.components) continue
      map.set(v.productId, [...(map.get(v.productId) ?? []), v])
    }
    return map
  }, [variants])

  const components = combo.components ?? []

  const groups = components.map((component) => {
    const required = component.quantity * quantity
    const all = component.products.flatMap((p) => variantsByProduct.get(p.productId) ?? [])
    // Un componente con una sola variante para elegir se completa solo.
    const single = all.length === 1
    const rows = all.map((variant) => {
      const amount = single ? required : (picked[variant.id] ?? 0)
      const stock = available(variant.id)
      const source = sourceFor(variant, amount, stock)
      return { variant, amount, stock, source, short: source === "stock" && amount > stock }
    })
    const chosen = rows.reduce((sum, r) => sum + r.amount, 0)
    const products = component.products.filter((p) => variantsByProduct.has(p.productId))
    const names = shortNames(products.map((p) => p.productName))
    const shownId = shown[component.id] ?? products[0]?.productId
    const genders = GENDERS.filter((g) => rows.some((r) => r.variant.productId === shownId && r.variant.gender === g))
    const genderId = genders.includes(shownGender[component.id]) ? shownGender[component.id] : genders[0]
    return {
      component,
      required,
      rows,
      single,
      chosen,
      products: products.map((p, i) => ({
        ...p,
        short: names[i],
        picked: rows.filter((r) => r.variant.productId === p.productId).reduce((sum, r) => sum + r.amount, 0),
      })),
      shownId,
      genders,
      genderId,
      complete: chosen === required,
      short: rows.some((r) => r.short),
    }
  })
  const ready = groups.length > 0 && groups.every((g) => g.complete && !g.short && g.rows.length > 0)

  const selection = groups.flatMap((g) =>
    g.rows.filter((r) => r.amount > 0).map((r) => ({ variantId: r.variant.id, quantity: r.amount, source: r.source }))
  )
  const extra = comboExtraUsd(selection, (id) => variants.find((v) => v.id === id)?.extraUsd)
  const comboPrice = priceMethodId ? combo.pricesUsd[priceMethodId] : undefined

  if (!detailed) {
    return (
      <>
        <DialogHeader className="min-w-0 pr-8">
          <DialogTitle>{combo.productName}</DialogTitle>
          <DialogDescription>Elige cuántos combos cotizar y si quieres especificar los detalles de sus piezas ahora.</DialogDescription>
        </DialogHeader>

        <div className="grid min-w-0 gap-3">
          <div className="flex items-center justify-between gap-3 rounded-lg border p-3">
            <span className="text-sm font-medium">Cantidad de combos</span>
            <QuantityStepper value={quantity} onChange={setQuantity} label="combos" />
          </div>

          <div className="grid gap-1 rounded-lg border p-3 text-sm">
            {comboPrice !== undefined && (
              <div className="flex items-baseline justify-between gap-2">
                <span className="text-muted-foreground">Precio base ({usd(comboPrice)} c/u)</span>
                <span className="font-medium tabular-nums">{usd(round(comboPrice * quantity))}</span>
              </div>
            )}
            {components.length > 0 && (
              <p className="text-xs text-muted-foreground">{components.map((c) => `${c.quantity} × ${c.name}`).join(" · ")}</p>
            )}
          </div>

          <div className="grid gap-1 rounded-lg border p-3">
            <span className="text-sm font-medium">¿Especificar tallas, colores y género de las piezas?</span>
            <p className="text-xs text-muted-foreground">
              Si eliges &ldquo;No&rdquo;, se cotiza al precio base del combo. Podrás detallarlo después o en una nueva versión antes de pasarlo a pedido.
            </p>
          </div>
        </div>

        <DialogFooter className="gap-2 sm:flex-wrap">
          <Button type="button" variant="outline" className="h-11 md:h-9" onClick={() => setDetailed(true)}>
            Sí, detallar piezas
          </Button>
          <Button type="button" className="h-11 md:h-9" onClick={() => onConfirm({ quantity, components: [] })}>
            No, agregar {quantity > 1 ? `${quantity} combos` : "combo"}
            {comboPrice !== undefined && ` · ${usd(round(comboPrice * quantity))}`}
          </Button>
        </DialogFooter>
      </>
    )
  }

  return (
    <>
      <DialogHeader className="min-w-0 pr-8">
        <DialogTitle>{combo.productName}</DialogTitle>
        <DialogDescription>
          {allowUndetailed
            ? "Elige cada pieza: el modelo (si hay varios), la talla y el color. Si una cobra recargo, se suma al combo."
            : "Elige cada pieza: el modelo (si hay varios), la talla y el color. El stock se descuenta de cada una; si una cobra recargo, se suma al combo."}
        </DialogDescription>
      </DialogHeader>

      <div className="flex items-center justify-between gap-3 rounded-lg border p-3">
        <span className="text-sm font-medium">Cantidad de combos</span>
        <QuantityStepper value={quantity} onChange={setQuantity} label="combos" />
      </div>

      <div className="grid min-w-0 gap-4">
        {groups.map(({ component, required, rows, single, chosen, products, shownId, genders, genderId, complete, short }) => (
          <section key={component.id} className="grid gap-2">
            <div className="flex items-center justify-between gap-2">
              <h3 className="text-sm font-medium">{component.name}</h3>
              {rows.length === 0 ? (
                <StatusBadge tone="error">Sin variantes activas</StatusBadge>
              ) : complete && !short ? (
                <StatusBadge tone="success">
                  {chosen} de {required}
                </StatusBadge>
              ) : (
                <StatusBadge tone="warning">
                  {chosen} de {required}
                </StatusBadge>
              )}
            </div>
            {products.length > 1 && (
              <ChoiceChips
                label={`Modelo de ${component.name}`}
                options={products.map((p) => ({ value: p.productId, label: p.short, hint: p.picked > 0 ? `· ${p.picked}` : undefined }))}
                value={shownId ?? null}
                onChange={(value) => setShown((prev) => ({ ...prev, [component.id]: value }))}
              />
            )}
            {genders.length > 1 && (
              <ChoiceChips
                label={`Género de ${component.name}`}
                options={genders.map((g) => {
                  const count = rows.filter((r) => r.variant.productId === shownId && r.variant.gender === g).reduce((sum, r) => sum + r.amount, 0)
                  return { value: g, label: GENDER_LABELS[g], hint: count > 0 ? `· ${count}` : undefined }
                })}
                value={genderId ?? null}
                onChange={(value) => setShownGender((prev) => ({ ...prev, [component.id]: value as ProductGender }))}
              />
            )}
            <ul className="divide-y rounded-lg border">
              {rows
                .filter((r) => products.length <= 1 || r.variant.productId === shownId)
                .filter((r) => genders.length <= 1 || r.variant.gender === genderId)
                .map(({ variant, amount, stock, source, short: isShort }) => (
                  <li key={variant.id} className={cn("flex items-center gap-3 p-2.5", amount > 0 && "bg-muted/50")}>
                    <div className="grid min-w-0 flex-1 gap-0.5">
                      <span className="flex items-center gap-1.5 text-sm">
                        {amount > 0 && <CheckIcon className="size-3.5" aria-hidden />}
                        {variant.variantLabel}
                        {variant.extraUsd > 0 && <span className="text-xs text-muted-foreground tabular-nums">+{usd(variant.extraUsd)}</span>}
                      </span>
                      <span className="text-xs text-muted-foreground">
                        {source === "made_to_order" ? "Por encargo" : `Hay ${stock}`}
                        {isShort && " · no alcanza"}
                      </span>
                    </div>
                    {!single && (
                      <QuantityStepper
                        min={0}
                        value={amount}
                        label={`${variant.productName} ${variant.variantLabel}`}
                        max={required - chosen + amount}
                        onChange={(v) => setPicked((prev) => ({ ...prev, [variant.id]: v }))}
                      />
                    )}
                  </li>
                ))}
            </ul>
          </section>
        ))}
      </div>

      <DialogFooter className="gap-2 sm:flex-wrap">
        {allowUndetailed && !startDetailed && (
          <Button type="button" variant="outline" className="h-11 md:h-9" onClick={() => setDetailed(false)}>
            Sin detallar
          </Button>
        )}
        <Button type="button" className="h-11 md:h-9" disabled={!ready} onClick={() => onConfirm({ quantity, components: selection })}>
          Agregar {quantity > 1 ? `${quantity} combos` : "combo"}
          {comboPrice !== undefined
            ? ` · ${usd(round(comboPrice * quantity + extra))}`
            : extra > 0 && ` (+${usd(extra)} de recargo)`}
        </Button>
      </DialogFooter>
    </>
  )
}

export default ComboPickerDialog
