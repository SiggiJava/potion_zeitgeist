defmodule PotionZeitgeistWeb.Admin.InvoiceFormLive do
  @moduledoc """
  Creates and edits invoice drafts: pick a month or another service period,
  select its unbilled time entries and flat hours, enter one hourly rate or
  one per project, add other items such as material, and see the amount.

  The form works on plain params (not a changeset) because the selection,
  rates, descriptions and other items are not fields of the invoice. Errors
  of the last save are shown through `to_form/2`'s `:errors`.

  Time entries and flat hours are selected by their ids, kept apart in
  `:selected` and `:selected_bookings`. Only those the page lists for the
  service period are billed; selected ones that drop out of the list when
  the period changes stay selected for when it lists them again.

  The other items are rows the page adds and removes itself, each with an
  id of its own, see `merge_manual_items/2`.
  """
  use PotionZeitgeistWeb, :live_view

  alias PotionZeitgeist.{Invoicing, LocalTime}
  alias PotionZeitgeist.Invoicing.{Calculation, Format, Invoice, ManualItem}

  on_mount {PotionZeitgeistWeb.UserAuth, :ensure_admin}

  @base_deleted "That invoice was deleted in the meantime."

  @impl true
  def mount(params, _session, socket) do
    today = Invoicing.today()
    socket = assign(socket, today: today, templates: Invoicing.list_templates(), errors: [])

    case socket.assigns.live_action do
      :new -> mount_new(socket, params["from"])
      :edit -> mount_edit(socket, Invoicing.get_invoice!(params["id"]))
    end
  end

  defp mount_new(socket, base_id) do
    today = socket.assigns.today
    base_invoices = Invoicing.base_invoices()

    # A link from an invoice page names its invoice, which may have been
    # deleted since; a reconnect mounts again with the same link.
    from = base_id && Invoicing.get_invoice(base_id)

    base =
      cond do
        from -> from
        # With a single client, start from the last invoice right away.
        length(base_invoices) == 1 -> hd(base_invoices)
        true -> nil
      end

    params = Invoicing.new_invoice_params(today, base)

    {params, selected_ids} =
      case base do
        nil ->
          {params, {[], []}}

        # A corrected invoice bills the same service period, entries, flat
        # hours and other items again.
        %Invoice{status: "cancelled"} ->
          {params
           |> Map.merge(Invoicing.period_params({base.period_start, base.period_end}))
           |> Map.put("manual_items", Invoicing.manual_item_rows(base)),
           {Invoicing.entry_ids(base), Invoicing.booking_ids(base)}}

        # The next invoice bills the time after the period of `base`, up
        # to the end of that month, but not beyond the current month.
        _ ->
          next_day = Date.add(base.period_end, 1)

          period =
            if Date.compare(next_day, Date.end_of_month(today)) == :gt,
              do: Invoicing.month_range(today),
              else: {next_day, Date.end_of_month(next_day)}

          {Map.merge(params, Invoicing.period_params(period)), :projects}
      end

    # Periods of saved invoices are valid; the previous month is the
    # fallback all the same.
    period =
      case Invoicing.parse_period(params) do
        {:ok, period} -> period
        :error -> today |> Date.beginning_of_month() |> Date.add(-1) |> Invoicing.month_range()
      end

    params = Map.merge(params, Invoicing.period_params(period))

    socket =
      socket
      |> assign(:page_title, "New invoice")
      |> assign(:invoice, %Invoice{})
      |> assign(:base_invoices, base_invoices)
      |> assign(:params, params)
      |> load_period(period)

    socket =
      case selected_ids do
        :projects -> select_base_projects(socket, base)
        {entry_ids, booking_ids} -> select(socket, entry_ids, booking_ids)
      end

    socket = if base_id && !from, do: put_flash(socket, :error, @base_deleted), else: socket

    {:ok, refresh(socket)}
  end

  defp mount_edit(socket, %Invoice{status: "draft"} = invoice) do
    params = Invoicing.edit_invoice_params(invoice)

    {:ok,
     socket
     |> assign(:page_title, "Edit draft invoice")
     |> assign(:invoice, invoice)
     |> assign(:base_invoices, [])
     |> assign(:params, params)
     |> load_period({invoice.period_start, invoice.period_end})
     |> select(params["entry_ids"], params["booking_ids"])
     |> refresh()}
  end

  defp mount_edit(socket, invoice) do
    {:ok,
     socket
     |> put_flash(:error, "Issued invoices can no longer be edited.")
     |> push_navigate(to: ~p"/admin/invoices/#{invoice}")}
  end

  @impl true
  def handle_event("validate", %{"invoice" => incoming} = event, socket) do
    {:noreply,
     socket |> apply_params(incoming, event["_target"]) |> assign(:errors, []) |> refresh()}
  end

  # The due date is optional. A date field is hard to empty in some
  # browsers (Safari), so the form has a button for it.
  @impl true
  def handle_event("remove_due_date", _params, socket) do
    {:noreply,
     socket
     |> assign(:params, Map.put(socket.assigns.params, "due_date", ""))
     |> assign(:errors, Keyword.delete(socket.assigns.errors, :due_date))
     |> refresh()}
  end

  # After a reconnect the browser sends the form as it was to a freshly
  # mounted page, which does not know the rows of other items added or
  # removed before, so they are taken over as sent. A row whose id repeats
  # one before it gets an id of its own, so that typing into it or
  # removing it never changes the other row.
  @impl true
  def handle_event("recover", %{"invoice" => incoming}, socket) when is_map(incoming) do
    {rows, _ids} =
      incoming
      |> ManualItem.rows()
      |> Enum.map(&recovered_row/1)
      |> Enum.map_reduce(MapSet.new(), fn row, ids ->
        row =
          if MapSet.member?(ids, row["id"]),
            do: ManualItem.new_row(Map.take(row, ManualItem.fields())),
            else: row

        {row, MapSet.put(ids, row["id"])}
      end)

    socket = put_manual_rows(socket, rows)
    others = Map.delete(incoming, "manual_items")

    {:noreply, socket |> apply_params(others, nil) |> assign(:errors, []) |> refresh()}
  end

  def handle_event("recover", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("add_manual_item", _params, socket) do
    rows = manual_rows(socket) ++ [ManualItem.new_row()]
    {:noreply, socket |> put_manual_rows(rows) |> refresh()}
  end

  @impl true
  def handle_event("remove_manual_item", %{"id" => id}, socket) do
    rows = Enum.reject(manual_rows(socket), &(&1["id"] == id))
    {:noreply, socket |> put_manual_rows(rows) |> refresh()}
  end

  @impl true
  def handle_event("toggle_group", %{"key" => key}, socket) do
    group = Enum.find(socket.assigns.groups, %{entries: [], bookings: []}, &(&1.key == key))
    %{selected: selected, selected_bookings: selected_bookings} = socket.assigns

    entry_ids = Enum.map(group.entries, &to_string(&1.id))
    booking_ids = Enum.map(group.bookings, &to_string(&1.id))

    all? =
      Enum.all?(entry_ids, &MapSet.member?(selected, &1)) and
        Enum.all?(booking_ids, &MapSet.member?(selected_bookings, &1))

    toggle = fn ids, set ->
      if all?,
        do: Enum.reduce(ids, set, &MapSet.delete(&2, &1)),
        else: Enum.reduce(ids, set, &MapSet.put(&2, &1))
    end

    {:noreply,
     socket
     |> assign(:selected, toggle.(entry_ids, selected))
     |> assign(:selected_bookings, toggle.(booking_ids, selected_bookings))
     |> refresh()}
  end

  @impl true
  def handle_event("select_all", _params, socket) do
    {entries, bookings} = listed(socket)

    {:noreply,
     socket
     |> assign(:selected, MapSet.union(socket.assigns.selected, entries))
     |> assign(:selected_bookings, MapSet.union(socket.assigns.selected_bookings, bookings))
     |> refresh()}
  end

  @impl true
  def handle_event("select_none", _params, socket) do
    {:noreply, socket |> select([], []) |> refresh()}
  end

  @impl true
  def handle_event("save", %{"invoice" => incoming}, socket) do
    socket = apply_params(socket, incoming, nil)

    {entry_ids, booking_ids} = billed_ids(socket)

    params =
      socket.assigns.params
      |> Map.put("entry_ids", entry_ids)
      |> Map.put("booking_ids", booking_ids)

    result =
      case socket.assigns.invoice do
        %Invoice{id: nil} -> Invoicing.create_draft(params)
        invoice -> Invoicing.update_draft(invoice, params)
      end

    case result do
      {:ok, invoice} ->
        {:noreply,
         socket
         |> put_flash(:info, "Draft saved. Check the preview, then issue the invoice.")
         |> push_navigate(to: ~p"/admin/invoices/#{invoice}")}

      {:error, %Ecto.Changeset{} = changeset} ->
        # A template deleted in the meantime must not be offered again.
        {:noreply,
         socket
         |> assign(:errors, changeset.errors)
         |> assign(:templates, Invoicing.list_templates())
         |> refresh()}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> put_flash(:error, "This draft was deleted in the meantime.")
         |> push_navigate(to: ~p"/admin/invoices")}

      {:error, :not_draft} ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "This invoice was issued in the meantime and can no longer be edited."
         )
         |> push_navigate(to: ~p"/admin/invoices/#{socket.assigns.invoice}")}
    end
  end

  # Takes over the submitted form values. Rate and description fields only
  # exist for the projects of the shown period, so values typed for other
  # periods are kept. A new month or service period reloads its entries;
  # picking a base invoice copies its recipient, rates and so on.
  #
  # `target` is the field that changed. After a reconnect LiveView resends the
  # whole form with the first field as target, so the base invoice is only
  # applied when the user picked it, and never over values typed since.
  defp apply_params(socket, incoming, target) do
    old = socket.assigns.params
    incoming = drop_unused(incoming)

    params =
      old
      |> Map.merge(
        Map.drop(incoming, ["rates", "descriptions", "entry_ids", "booking_ids", "manual_items"])
      )
      |> Map.put("rates", Map.merge(old["rates"] || %{}, drop_unused(incoming["rates"])))
      |> Map.put(
        "descriptions",
        Map.merge(old["descriptions"] || %{}, drop_unused(incoming["descriptions"]))
      )
      |> Map.put("manual_items", merge_manual_items(old["manual_items"] || [], incoming))

    month = Invoicing.parse_month(params["month"])
    base_id = params["base_id"]
    selected = incoming |> Map.get("entry_ids", []) |> List.wrap()
    selected_bookings = incoming |> Map.get("booking_ids", []) |> List.wrap()

    period_changed? =
      params["period_start"] != old["period_start"] or params["period_end"] != old["period_end"]

    listed_before = listed(socket)

    cond do
      # Picking a month bills the whole month.
      month && params["month"] != old["month"] ->
        socket
        |> put_period(params, Invoicing.month_range(month))
        |> take_selection(selected, selected_bookings, listed_before)

      # While a day is cleared or before the start, the entries of the last
      # valid period stay; saving shows what is wrong.
      period_changed? ->
        socket =
          case Invoicing.parse_period(params) do
            {:ok, period} -> put_period(socket, params, period)
            :error -> assign(socket, :params, params)
          end

        take_selection(socket, selected, selected_bookings, listed_before)

      target == ["invoice", "base_id"] and base_id not in [nil, ""] and
          base_id != old["base_id"] ->
        apply_base(socket, params, Invoicing.get_invoice(base_id))

      true ->
        socket
        |> assign(:params, params)
        |> take_selection(selected, selected_bookings, listed_before)
    end
  end

  # A base invoice deleted in another tab is dropped from the select.
  defp apply_base(socket, params, nil) do
    socket
    |> assign(:params, Map.put(params, "base_id", ""))
    |> assign(:base_invoices, Invoicing.base_invoices())
    |> put_flash(:error, @base_deleted)
  end

  defp apply_base(socket, params, base) do
    socket
    |> assign(:params, Invoicing.apply_base(params, base))
    |> select_base_projects(base)
  end

  # On change, LiveView marks fields the user has not touched yet with
  # "_unused_<name>" keys. Kept in the params, they would hide the errors of
  # those fields after a save.
  defp drop_unused(params) when is_map(params) do
    Map.reject(params, fn {key, _value} -> String.starts_with?(key, "_unused_") end)
  end

  defp drop_unused(_params), do: %{}

  # Typed values only update the rows of other items the page has, found by
  # their ids: a row added a moment ago stays when the browser sends the
  # form from before it was added, and a row removed a moment ago stays
  # removed when the browser sends it once more.
  defp merge_manual_items(rows, incoming) do
    typed =
      incoming
      |> ManualItem.rows()
      |> Map.new(fn row -> {row["id"], row |> drop_unused() |> Map.take(ManualItem.fields())} end)

    Enum.map(rows, fn row -> Map.merge(row, Map.get(typed, row["id"], %{})) end)
  end

  defp recovered_row(row) do
    values = row |> drop_unused() |> Map.take(ManualItem.fields())

    case row["id"] do
      id when is_binary(id) and id != "" -> values |> ManualItem.new_row() |> Map.put("id", id)
      _ -> ManualItem.new_row(values)
    end
  end

  defp manual_rows(socket), do: socket.assigns.params["manual_items"] || []

  defp put_manual_rows(socket, rows),
    do: assign(socket, :params, Map.put(socket.assigns.params, "manual_items", rows))

  # The days of `period` and the month select (empty for a period that is
  # not a whole month) go into the params, and its entries are loaded.
  defp put_period(socket, params, period) do
    socket
    |> assign(:params, Map.merge(params, Invoicing.period_params(period)))
    |> load_period(period)
  end

  defp load_period(socket, period) do
    entries = Invoicing.billable_entries(period, socket.assigns.invoice)
    bookings = Invoicing.billable_bookings(period, socket.assigns.invoice)
    user_ids = Enum.map(entries, & &1.user_id) ++ Enum.map(bookings, & &1.user_id)

    socket
    |> assign(:period, period)
    |> assign(:entries, entries)
    |> assign(:bookings, bookings)
    |> assign(:groups, Calculation.group_entries(entries, bookings))
    |> assign(:show_users, user_ids |> Enum.uniq() |> length() > 1)
    |> assign(:running_count, Invoicing.running_entry_count(period))
    |> assign(:month_options, month_options(socket.assigns.today, socket.assigns.invoice, period))
  end

  # Selects the given entries and flat hours of the list, and nothing else.
  defp select(socket, entry_ids, booking_ids) do
    socket
    |> assign(:selected, shown_ids(entry_ids, socket.assigns.entries))
    |> assign(:selected_bookings, shown_ids(booking_ids, socket.assigns.bookings))
  end

  # The selected entries and flat hours the page lists, which are billed.
  defp billed_ids(socket) do
    {entries, bookings} = listed(socket)

    {socket.assigns.selected |> MapSet.intersection(entries) |> MapSet.to_list(),
     socket.assigns.selected_bookings |> MapSet.intersection(bookings) |> MapSet.to_list()}
  end

  # Ids of the time entries and flat hours the page lists, as strings.
  defp listed(socket) do
    {MapSet.new(socket.assigns.entries, &to_string(&1.id)),
     MapSet.new(socket.assigns.bookings, &to_string(&1.id))}
  end

  # Takes over the checkboxes the browser sent with the form: of the entries
  # and flat hours it listed (`listed_before`) or the page lists now, the
  # ones sent are selected and the others not. Selected ones the browser
  # did not list stay selected, so entries that dropped out of the list for
  # another period come back checked.
  defp take_selection(socket, entry_ids, booking_ids, {entries_before, bookings_before}) do
    {entries_now, bookings_now} = listed(socket)
    %{selected: selected, selected_bookings: selected_bookings} = socket.assigns

    socket
    |> assign(:selected, merge_selection(selected, entry_ids, entries_before, entries_now))
    |> assign(
      :selected_bookings,
      merge_selection(selected_bookings, booking_ids, bookings_before, bookings_now)
    )
  end

  defp merge_selection(selected, sent_ids, listed_before, listed_now) do
    sent =
      sent_ids
      |> List.wrap()
      |> MapSet.new(&to_string/1)
      |> MapSet.intersection(MapSet.union(listed_before, listed_now))

    selected |> MapSet.difference(listed_before) |> MapSet.union(sent)
  end

  defp shown_ids(ids, records) do
    shown = MapSet.new(records, &to_string(&1.id))
    (ids || []) |> List.wrap() |> MapSet.new(&to_string/1) |> MapSet.intersection(shown)
  end

  defp select_base_projects(socket, base) do
    keys = base |> Invoicing.item_keys() |> MapSet.new()
    billed? = &MapSet.member?(keys, Calculation.item_key(&1.project_id))

    select(
      socket,
      for(entry <- socket.assigns.entries, billed?.(entry), do: entry.id),
      for(booking <- socket.assigns.bookings, billed?.(booking), do: booking.id)
    )
  end

  defp refresh(socket) do
    %{params: params, errors: errors} = socket.assigns
    entry? = &MapSet.member?(socket.assigns.selected, to_string(&1.id))
    booking? = &MapSet.member?(socket.assigns.selected_bookings, to_string(&1.id))

    {selected_entries, unselected_entries} = Enum.split_with(socket.assigns.entries, entry?)
    {selected_bookings, unselected_bookings} = Enum.split_with(socket.assigns.bookings, booking?)

    group_stats =
      Map.new(socket.assigns.groups, fn group ->
        entries = Enum.filter(group.entries, entry?)
        bookings = Enum.filter(group.bookings, booking?)
        selected = length(entries) + length(bookings)

        {group.key,
         %{
           selected: selected,
           count: length(group.entries) + length(group.bookings),
           all?: selected == length(group.entries) + length(group.bookings),
           minutes: minutes(entries, bookings)
         }}
      end)

    preview = Invoicing.preview(selected_entries, selected_bookings, params)

    socket
    |> assign(:group_stats, group_stats)
    |> assign(:preview, preview)
    |> assign(:item_amounts, item_amounts(preview))
    |> assign(:show_item_errors?, Keyword.has_key?(errors, :manual_items))
    |> assign(:unselected_count, length(unselected_entries) + length(unselected_bookings))
    |> assign(:unselected_minutes, minutes(unselected_entries, unselected_bookings))
    |> assign(:form, to_form(params, as: :invoice, errors: errors))
    |> assign(:due_date_gap, due_date_gap(params, socket.assigns.templates))
  end

  defp minutes(entries, bookings) do
    Enum.sum(Enum.map(entries, &Calculation.entry_minutes/1)) +
      Enum.sum(Enum.map(bookings, & &1.minutes))
  end

  defp due_date?(params), do: params["due_date"] not in [nil, ""]

  # Without a due date, a template that prints {{faellig_am}} outside its
  # block leaves a gap in the letter. The template is the one the select
  # shows (its first one when none is picked), read again, as it may have
  # been fixed in another tab since.
  defp due_date_gap(params, templates) do
    shown =
      Enum.find(templates, List.first(templates), &(to_string(&1.id) == params["template_id"]))

    with false <- due_date?(params),
         %{id: id} <- shown,
         %{} = template <- Invoicing.get_template(id) do
      template
      |> Map.take([:sender, :tax_id, :subject, :body, :footer])
      |> Invoicing.due_date_gap()
    else
      _ -> nil
    end
  end

  # The months to pick; a service period that is not one whole month shows
  # as "Custom period" on top.
  defp month_options(today, invoice, {first, last}) do
    whole_month? = Invoicing.whole_month?(first, last)

    months =
      today
      |> Invoicing.month_choices(invoice, if(whole_month?, do: first))
      |> Enum.map(fn {month, minutes} ->
        label = Calendar.strftime(month, "%B %Y")

        label =
          if minutes > 0, do: "#{label} · #{Format.duration(minutes)} h unbilled", else: label

        {label, Invoicing.month_param(month)}
      end)

    if whole_month?, do: months, else: [{"Custom period", ""} | months]
  end

  # "December 2026", or "01.12.2026 – 19.12.2026" for a period that is not
  # one whole month.
  defp period_text({first, last}) do
    if Invoicing.whole_month?(first, last),
      do: Calendar.strftime(first, "%B %Y"),
      else: Format.period(first, last)
  end

  defp base_options(invoices) do
    [
      {"Nothing, start empty", ""}
      | Enum.map(invoices, fn invoice ->
          recipient =
            invoice.recipient |> String.split(["\r\n", "\n"]) |> List.first("") |> String.trim()

          {"#{recipient} · #{invoice.number || "draft"} · #{period_text({invoice.period_start, invoice.period_end})}",
           to_string(invoice.id)}
        end)
    ]
  end

  defp template_options(templates), do: Enum.map(templates, &{&1.name, to_string(&1.id)})

  defp group_summary(stats) do
    "· #{stats.selected} of #{stats.count} selected · #{Format.duration(stats.minutes)} h"
  end

  defp group_name(%{project_name: nil}), do: "No project"
  defp group_name(%{project_name: name}), do: name

  # The message for `field` of a row of other items. One about a field left
  # blank only shows after a save, not while the row is being filled in.
  defp item_errors(preview, row, field, show_all?) do
    case get_in(preview.manual_errors, [row["id"], field]) do
      nil -> []
      message -> if show_all? or row[field] not in [nil, ""], do: [message], else: []
    end
  end

  defp item_amount_error(preview, row) do
    get_in(preview.manual_errors, [row["id"], "amount"])
  end

  defp summary_quantity(%{kind: "manual"} = item),
    do: String.trim("#{Format.quantity(item.quantity)} #{item.unit}")

  defp summary_quantity(item), do: "#{Format.hours(item.hours)} h"

  defp summary_price(%{kind: "manual"} = item), do: Format.money(item.unit_price)
  defp summary_price(%{hourly_rate: nil}), do: "?"
  defp summary_price(item), do: Format.money(item.hourly_rate)

  # The amounts of the complete rows of other items, by row id.
  defp item_amounts(preview) do
    for %{kind: "manual"} = item <- preview.items, into: %{}, do: {item.row_id, item.amount}
  end

  defp item_amount(amounts, row) do
    case amounts[row["id"]] do
      nil -> "–"
      amount -> Format.money(amount)
    end
  end

  defp error_message(errors, field) do
    case Keyword.get(errors, field) do
      nil -> nil
      error -> translate_error(error)
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <div>
        <.link
          navigate={if @invoice.id, do: ~p"/admin/invoices/#{@invoice}", else: ~p"/admin/invoices"}
          class="text-sm text-base-content/60 hover:underline"
        >
          ← {if @invoice.id, do: "Back to the draft", else: "Invoices"}
        </.link>
        <h1 class="text-2xl font-bold">{@page_title}</h1>
      </div>

      <%!-- The server checks the fields. A date field emptied only in part
           (one segment cleared in Safari) is invalid to the browser, which
           would refuse to send the form, so the draft could not be saved. --%>
      <.form
        for={@form}
        id="invoice-form"
        phx-change="validate"
        phx-submit="save"
        phx-auto-recover="recover"
        novalidate
      >
        <input type="hidden" name="invoice[entry_ids][]" value="" />
        <input type="hidden" name="invoice[booking_ids][]" value="" />

        <div class="grid gap-6 lg:grid-cols-[minmax(0,1fr)_20rem]">
          <div class="space-y-6 min-w-0">
            <section class="card bg-base-100 shadow">
              <div class="card-body gap-3">
                <h2 class="card-title text-base">1. Time entries and flat hours</h2>

                <div class="grid gap-x-4 sm:grid-cols-2">
                  <.input
                    field={@form[:month]}
                    id="invoice-month"
                    type="select"
                    label="Month"
                    options={@month_options}
                  />
                  <.input
                    :if={@base_invoices != []}
                    field={@form[:base_id]}
                    id="invoice-base"
                    type="select"
                    label="Start from invoice"
                    options={base_options(@base_invoices)}
                  />
                </div>
                <div class="grid gap-x-4 sm:grid-cols-2">
                  <%!-- Sent when the field is left: while a day is typed, the
                       date field holds days in between, such as the 1st on
                       the way to the 19th. --%>
                  <.input
                    field={@form[:period_start]}
                    id="invoice-period-start"
                    type="date"
                    label="Service period from"
                    phx-debounce="blur"
                  />
                  <.input
                    field={@form[:period_end]}
                    id="invoice-period-end"
                    type="date"
                    label="Service period to"
                    phx-debounce="blur"
                  />
                </div>
                <p id="period-hint" class="text-xs text-base-content/50 -mt-2">
                  Picking a month bills the whole month. Change the days to bill part of a month
                  or several months; the invoice prints them as Leistungszeitraum. Entries count
                  for the day they were clocked in, as in the export. Flat hours show when the
                  period has days in the month they are booked for.
                </p>

                <div
                  :if={@running_count > 0}
                  id="running-warning"
                  role="alert"
                  class="alert alert-warning py-2"
                >
                  <.icon name="hero-clock" class="size-5" />
                  <span class="text-sm">
                    {@running_count} running {if @running_count == 1,
                      do: "entry is",
                      else: "entries are"} in this period. Clock out first to bill them.
                  </span>
                </div>

                <p
                  :if={error_message(@errors, :entries)}
                  id="entries-error"
                  class="text-sm text-error"
                >
                  <.icon name="hero-exclamation-circle" class="size-4" />
                  {error_message(@errors, :entries)}
                </p>

                <%= if @groups == [] do %>
                  <div id="no-entries" class="text-center py-10 text-base-content/60">
                    <.icon name="hero-inbox" class="size-10 text-base-content/30" />
                    <p class="mt-2">No unbilled time in {period_text(@period)}.</p>
                  </div>
                <% else %>
                  <div class="flex gap-2 justify-end">
                    <button
                      type="button"
                      id="select-all"
                      phx-click="select_all"
                      class="btn btn-ghost btn-xs"
                    >
                      Select all
                    </button>
                    <button
                      type="button"
                      id="select-none"
                      phx-click="select_none"
                      class="btn btn-ghost btn-xs"
                    >
                      Select none
                    </button>
                  </div>

                  <div
                    :for={group <- @groups}
                    id={"group-#{group.key}"}
                    class="@container rounded-box border border-base-300"
                  >
                    <div class="flex items-center justify-between gap-3 px-3 py-2 bg-base-200 rounded-t-box">
                      <div class="min-w-0">
                        <span class="font-semibold">{group_name(group)}</span>
                        <span class="text-sm text-base-content/60">
                          {group_summary(@group_stats[group.key])}
                        </span>
                      </div>
                      <button
                        type="button"
                        id={"toggle-group-#{group.key}"}
                        phx-click="toggle_group"
                        phx-value-key={group.key}
                        class="btn btn-ghost btn-xs"
                      >
                        {if @group_stats[group.key].all?,
                          do: "Deselect project",
                          else: "Select project"}
                      </button>
                    </div>
                    <table class="table table-sm table-fixed w-full">
                      <tbody>
                        <tr :for={booking <- group.bookings} id={"booking-row-#{booking.id}"}>
                          <td class="w-10">
                            <input
                              type="checkbox"
                              id={"booking-#{booking.id}"}
                              name="invoice[booking_ids][]"
                              value={booking.id}
                              checked={MapSet.member?(@selected_bookings, to_string(booking.id))}
                              class="checkbox checkbox-sm"
                            />
                          </td>
                          <td class="w-24 whitespace-nowrap">
                            <label for={"booking-#{booking.id}"}>
                              {Calendar.strftime(booking.month, "%b %Y")}
                            </label>
                          </td>
                          <td :if={@show_users} class="hidden @md:table-cell w-32 truncate text-sm">
                            {booking.user && booking.user.name}
                          </td>
                          <td class="w-20 font-mono text-sm whitespace-nowrap">
                            {Format.duration(booking.minutes)} h
                          </td>
                          <td class="text-sm text-base-content/70" title={booking.notes}>
                            <span
                              :if={@show_users}
                              class="@md:hidden block truncate font-medium text-base-content"
                            >
                              {booking.user && booking.user.name}
                            </span>
                            <span class="block truncate">
                              <span class="badge badge-ghost badge-sm">Flat hours</span>
                              {booking.notes || ""}
                            </span>
                          </td>
                        </tr>
                        <tr :for={entry <- group.entries} id={"entry-row-#{entry.id}"}>
                          <td class="w-10">
                            <input
                              type="checkbox"
                              id={"entry-#{entry.id}"}
                              name="invoice[entry_ids][]"
                              value={entry.id}
                              checked={MapSet.member?(@selected, to_string(entry.id))}
                              class="checkbox checkbox-sm"
                            />
                          </td>
                          <td class="w-24 whitespace-nowrap">
                            <label for={"entry-#{entry.id}"}>
                              {entry.clock_in |> LocalTime.to_date() |> Date.to_string()}
                            </label>
                          </td>
                          <td :if={@show_users} class="hidden @md:table-cell w-32 truncate text-sm">
                            {entry.user && entry.user.name}
                          </td>
                          <td class="w-20 font-mono text-sm whitespace-nowrap">
                            {entry |> Calculation.entry_minutes() |> Format.duration()} h
                          </td>
                          <td class="text-sm text-base-content/70" title={entry.notes}>
                            <%!-- In a narrow box the user column is hidden; the name goes above the notes. --%>
                            <span
                              :if={@show_users}
                              class="@md:hidden block truncate font-medium text-base-content"
                            >
                              {entry.user && entry.user.name}
                            </span>
                            <span class="block truncate">{entry.notes || ""}</span>
                          </td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                <% end %>
              </div>
            </section>

            <section class="card bg-base-100 shadow">
              <div class="card-body gap-3">
                <h2 class="card-title text-base">2. Hourly rate</h2>
                <div class="flex flex-wrap gap-6">
                  <label class="flex items-center gap-2 cursor-pointer">
                    <input
                      type="radio"
                      id="rate-mode-single"
                      name="invoice[rate_mode]"
                      value="single"
                      checked={@params["rate_mode"] != "per_project"}
                      class="radio radio-sm"
                    /> One rate for all
                  </label>
                  <label class="flex items-center gap-2 cursor-pointer">
                    <input
                      type="radio"
                      id="rate-mode-per-project"
                      name="invoice[rate_mode]"
                      value="per_project"
                      checked={@params["rate_mode"] == "per_project"}
                      class="radio radio-sm"
                    /> Rate per project
                  </label>
                </div>

                <div :if={@params["rate_mode"] != "per_project"} class="max-w-xs">
                  <.input
                    field={@form[:hourly_rate]}
                    id="hourly-rate"
                    type="text"
                    inputmode="decimal"
                    label="Hourly rate (€)"
                    placeholder="e.g. 85"
                    phx-debounce="300"
                  />
                </div>

                <p :if={error_message(@errors, :rates)} id="rates-error" class="text-sm text-error">
                  <.icon name="hero-exclamation-circle" class="size-4" />
                  {error_message(@errors, :rates)}
                </p>

                <div :if={@groups != []} class="space-y-2">
                  <p class="text-sm text-base-content/60">
                    Text of each item on the invoice{if @params["rate_mode"] == "per_project",
                      do: " and its hourly rate"}:
                  </p>
                  <div
                    :for={group <- @groups}
                    class={[
                      "grid gap-2 items-end",
                      @params["rate_mode"] == "per_project" && "sm:grid-cols-[1fr_9rem]",
                      @group_stats[group.key].selected == 0 && "opacity-50"
                    ]}
                  >
                    <.input
                      id={"description-#{group.key}"}
                      name={"invoice[descriptions][#{group.key}]"}
                      value={@params["descriptions"][group.key]}
                      label={group_name(group)}
                      placeholder={Calculation.default_description(group)}
                      phx-debounce="300"
                    />
                    <.input
                      :if={@params["rate_mode"] == "per_project"}
                      id={"rate-#{group.key}"}
                      name={"invoice[rates][#{group.key}]"}
                      value={@params["rates"][group.key]}
                      label="Rate (€)"
                      inputmode="decimal"
                      placeholder="e.g. 85"
                      phx-debounce="300"
                      class={[
                        "w-full input",
                        @group_stats[group.key].selected > 0 &&
                          is_nil(Invoicing.parse_decimal(@params["rates"][group.key])) &&
                          "input-warning"
                      ]}
                    />
                  </div>
                </div>
              </div>
            </section>

            <section id="manual-items" class="card bg-base-100 shadow">
              <div class="card-body gap-3">
                <h2 class="card-title text-base">3. Other items</h2>
                <p class="text-sm text-base-content/60 -mt-2">
                  Material, flat fees and anything else not billed by the hour, with quantity,
                  unit and price per unit. They print after the time entries.
                </p>

                <p
                  :if={error_message(@errors, :manual_items) && @preview.manual_errors != %{}}
                  id="manual-items-error"
                  class="text-sm text-error"
                >
                  <.icon name="hero-exclamation-circle" class="size-4" />
                  {error_message(@errors, :manual_items)}
                </p>

                <div
                  :for={{row, index} <- Enum.with_index(@params["manual_items"])}
                  id={row["id"]}
                  class="rounded-box border border-base-300 px-3 pt-2"
                >
                  <input
                    type="hidden"
                    name={"invoice[manual_items][#{index}][id]"}
                    value={row["id"]}
                  />
                  <div class="flex items-end gap-2">
                    <div class="grow min-w-0">
                      <.input
                        id={"#{row["id"]}-description"}
                        name={"invoice[manual_items][#{index}][description]"}
                        value={row["description"]}
                        label="Description"
                        placeholder="e.g. Netzwerkkabel, 5 m"
                        phx-debounce="300"
                        errors={item_errors(@preview, row, "description", @show_item_errors?)}
                      />
                    </div>
                    <button
                      type="button"
                      id={"#{row["id"]}-remove"}
                      phx-click="remove_manual_item"
                      phx-value-id={row["id"]}
                      class="btn btn-ghost btn-sm gap-1 mb-3 text-error"
                      title="Remove this item"
                    >
                      <.icon name="hero-trash" class="size-4" /> Remove
                    </button>
                  </div>
                  <div class="grid gap-x-4 sm:grid-cols-4">
                    <.input
                      id={"#{row["id"]}-quantity"}
                      name={"invoice[manual_items][#{index}][quantity]"}
                      value={row["quantity"]}
                      label="Quantity"
                      inputmode="decimal"
                      placeholder="e.g. 2,5"
                      phx-debounce="300"
                      errors={item_errors(@preview, row, "quantity", @show_item_errors?)}
                    />
                    <.input
                      id={"#{row["id"]}-unit"}
                      name={"invoice[manual_items][#{index}][unit]"}
                      value={row["unit"]}
                      label="Unit (optional)"
                      list="unit-suggestions"
                      placeholder="e.g. Stk."
                      phx-debounce="300"
                      errors={item_errors(@preview, row, "unit", @show_item_errors?)}
                    />
                    <.input
                      id={"#{row["id"]}-unit-price"}
                      name={"invoice[manual_items][#{index}][unit_price]"}
                      value={row["unit_price"]}
                      label="Price per unit (€)"
                      inputmode="decimal"
                      placeholder="e.g. 12,50"
                      phx-debounce="300"
                      errors={item_errors(@preview, row, "unit_price", @show_item_errors?)}
                    />
                    <div class="fieldset mb-2">
                      <span class="label mb-1">Amount</span>
                      <span id={"#{row["id"]}-amount"} class="font-mono py-2">
                        {item_amount(@item_amounts, row)}
                      </span>
                      <span :if={item_amount_error(@preview, row)} class="text-sm text-error">
                        Amount {item_amount_error(@preview, row)}
                      </span>
                    </div>
                  </div>
                </div>

                <datalist id="unit-suggestions">
                  <option :for={unit <- ManualItem.unit_suggestions()} value={unit} />
                </datalist>

                <div>
                  <button
                    type="button"
                    id="add-manual-item"
                    phx-click="add_manual_item"
                    class="btn btn-ghost btn-sm gap-1"
                  >
                    <.icon name="hero-plus" class="size-4" /> Add item
                  </button>
                </div>
              </div>
            </section>

            <section class="card bg-base-100 shadow">
              <div class="card-body gap-3">
                <h2 class="card-title text-base">4. Invoice</h2>
                <.input
                  field={@form[:template_id]}
                  id="invoice-template"
                  type="select"
                  label="Letter template"
                  options={template_options(@templates)}
                  prompt={if @templates == [], do: "No template yet"}
                />
                <.input
                  field={@form[:recipient]}
                  id="invoice-recipient"
                  type="textarea"
                  label="Recipient (name and full address, at most 6 lines)"
                  rows="4"
                  phx-debounce="300"
                />
                <div class="grid gap-x-4 sm:grid-cols-2">
                  <.input
                    field={@form[:invoice_date]}
                    id="invoice-date"
                    type="date"
                    label="Invoice date"
                  />
                  <div>
                    <.input
                      field={@form[:due_date]}
                      id="invoice-due-date"
                      type="date"
                      label="Due date (optional)"
                    />
                    <button
                      :if={due_date?(@params)}
                      type="button"
                      id="remove-due-date"
                      phx-click="remove_due_date"
                      class="btn btn-ghost btn-xs gap-1 -mt-1"
                    >
                      <.icon name="hero-x-mark" class="size-4" /> No due date
                    </button>
                    <p
                      :if={!due_date?(@params)}
                      id="no-due-date"
                      class="text-xs text-base-content/60 -mt-1"
                    >
                      The invoice prints no due date.
                    </p>
                  </div>
                </div>
                <p class="text-xs text-base-content/50 -mt-2">
                  When you issue the invoice you can set its date again.
                </p>
                <p :if={@due_date_gap} id="due-date-gap" class="text-sm text-warning">
                  <.icon name="hero-exclamation-triangle" class="size-4" /> {@due_date_gap}
                </p>

                <div class="flex flex-wrap gap-6 mt-2">
                  <label class="flex items-center gap-2 cursor-pointer">
                    <input
                      type="radio"
                      id="tax-mode-small-business"
                      name="invoice[tax_mode]"
                      value="small_business"
                      checked={@params["tax_mode"] != "standard"}
                      class="radio radio-sm"
                    /> No VAT (small business, § 19 UStG)
                  </label>
                  <label class="flex items-center gap-2 cursor-pointer">
                    <input
                      type="radio"
                      id="tax-mode-standard"
                      name="invoice[tax_mode]"
                      value="standard"
                      checked={@params["tax_mode"] == "standard"}
                      class="radio radio-sm"
                    /> With VAT
                  </label>
                </div>
                <div :if={@params["tax_mode"] == "standard"} class="max-w-xs">
                  <.input
                    field={@form[:vat_rate]}
                    id="vat-rate"
                    type="text"
                    inputmode="decimal"
                    label="VAT rate (%)"
                    phx-debounce="300"
                  />
                </div>

                <.input
                  field={@form[:show_timesheet]}
                  id="show-timesheet"
                  type="checkbox"
                  label="Attach a time sheet"
                />
                <p class="text-xs text-base-content/60 -mt-1">
                  A second page with one row per day and item, including the notes.
                </p>
              </div>
            </section>
          </div>

          <aside class="lg:sticky lg:top-6 self-start">
            <div id="invoice-summary" class="card bg-base-100 shadow">
              <div class="card-body gap-3">
                <h2 class="card-title text-base">Summary</h2>

                <p :if={@preview.items == []} class="text-sm text-base-content/60">
                  Select time entries or flat hours, or add other items to bill.
                </p>

                <ul class="space-y-2">
                  <li :for={item <- @preview.items} class="text-sm">
                    <div class="font-medium">{item.description}</div>
                    <div class="flex justify-between gap-2 text-base-content/70">
                      <span class="font-mono">{summary_quantity(item)} × {summary_price(item)}</span>
                      <span class="font-mono">
                        {if item.amount, do: Format.money(item.amount), else: "rate missing"}
                      </span>
                    </div>
                  </li>
                </ul>

                <p
                  :if={@preview.manual_errors != %{}}
                  id="incomplete-items-hint"
                  class="text-xs text-warning"
                >
                  {map_size(@preview.manual_errors)} other {if map_size(@preview.manual_errors) == 1,
                    do: "item is",
                    else: "items are"} not complete yet and not counted.
                </p>

                <div class="border-t border-base-300 pt-2 space-y-1 text-sm">
                  <%= if @preview.tax_mode == "standard" do %>
                    <div class="flex justify-between">
                      <span>Net</span>
                      <span class="font-mono">{Format.money(@preview.totals.net)}</span>
                    </div>
                    <div class="flex justify-between">
                      <span>VAT {Format.percent(@preview.vat_rate)}</span>
                      <span class="font-mono">{Format.money(@preview.totals.vat)}</span>
                    </div>
                  <% end %>
                  <div class="flex justify-between font-bold text-base">
                    <span>Total</span>
                    <span id="summary-total" class="font-mono">
                      {Format.money(@preview.totals.gross)}
                    </span>
                  </div>
                  <div class="text-xs text-base-content/60">
                    {Format.hours(@preview.totals.hours)} hours billed
                  </div>
                </div>

                <p :if={@unselected_count > 0} id="unselected-hint" class="text-xs text-warning">
                  Not selected in this period: {@unselected_count} {if @unselected_count == 1,
                    do: "entry",
                    else: "entries"}, {Format.duration(@unselected_minutes)} h.
                </p>

                <p :if={@errors != []} class="text-sm text-error">
                  Please check the highlighted fields.
                </p>

                <button
                  type="submit"
                  id="save-draft"
                  class="btn btn-primary w-full"
                  phx-disable-with="Saving..."
                >
                  Save draft
                </button>
                <p class="text-xs text-base-content/50">
                  You can check the letter before issuing the invoice.
                </p>
              </div>
            </div>
          </aside>
        </div>
      </.form>
    </div>
    """
  end
end
