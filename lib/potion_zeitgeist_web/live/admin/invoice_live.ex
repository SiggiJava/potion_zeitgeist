defmodule PotionZeitgeistWeb.Admin.InvoiceLive do
  use PotionZeitgeistWeb, :live_view

  import PotionZeitgeistWeb.InvoiceComponents

  alias PotionZeitgeist.{Invoicing, LocalTime}
  alias PotionZeitgeist.Invoicing.{Format, Invoice}

  on_mount {PotionZeitgeistWeb.UserAuth, :ensure_admin}

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    {:ok,
     socket
     |> assign(:today, Invoicing.today())
     |> assign_invoice(Invoicing.get_invoice!(id))
     |> assign(:issue_form, nil)
     |> assign(:issue_warnings, [])
     |> assign(:last_issued, nil)
     |> assign(:released_numbers, [])
     |> assign(:confirm, nil)
     |> assign(:release_error, nil)}
  end

  defp assign_invoice(socket, invoice) do
    socket
    |> assign(:invoice, invoice)
    |> assign(:letter, Invoicing.letter(invoice))
    |> assign(:page_title, title(invoice))
    |> assign(:payment_form, payment_form(invoice, socket.assigns.today))
    |> assign(:number_now_used_by, number_now_used_by(invoice))
  end

  # The invoice that carries the released number of this one again.
  defp number_now_used_by(%{number_released_at: nil}), do: nil
  defp number_now_used_by(invoice), do: Invoicing.number_used_by(invoice.number)

  # A cancelled invoice can give its number back unless it has a payment
  # date, which shows the client had it.
  defp releasable?(invoice) do
    invoice.status == "cancelled" and is_nil(invoice.paid_on) and
      not Invoice.number_released?(invoice)
  end

  # Issued invoices without a payment date show the form to record it.
  defp payment_form(%{status: "issued", paid_on: nil} = invoice, today),
    do: invoice |> Invoicing.change_payment(today) |> to_form(as: :payment)

  defp payment_form(_invoice, _today), do: nil

  defp title(%{status: "draft"}), do: "Draft invoice"
  defp title(%{number: number}), do: "Invoice #{number}"

  @impl true
  def handle_event("show_issue", _params, socket) do
    changeset = Invoicing.change_issue(socket.assigns.invoice, Invoicing.today())

    {:noreply,
     socket
     |> assign(:last_issued, Invoicing.last_issued())
     |> assign(:released_numbers, Invoicing.released_numbers())
     |> assign_issue_form(changeset)}
  end

  @impl true
  def handle_event("cancel_issue", _params, socket) do
    {:noreply, assign(socket, :issue_form, nil)}
  end

  @impl true
  def handle_event("validate_issue", %{"issue" => params}, socket) do
    changeset = Invoicing.validate_issue(socket.assigns.invoice, params)

    {:noreply, assign_issue_form(socket, changeset)}
  end

  @impl true
  def handle_event("issue", %{"issue" => params}, socket) do
    case Invoicing.issue_invoice(socket.assigns.invoice, params) do
      {:ok, invoice} ->
        {:noreply,
         socket
         |> assign_invoice(invoice)
         |> assign(:issue_form, nil)
         |> put_flash(
           :info,
           "Invoice #{invoice.number} issued. Save it as PDF and keep the PDF you send for 8 years."
         )}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign_issue_form(socket, changeset)}

      {:error, _} ->
        {:noreply, reload(socket, "This invoice was issued in the meantime.")}
    end
  end

  @impl true
  def handle_event("confirm", %{"action" => action}, socket)
      when action in ~w(delete cancel release) do
    {:noreply, socket |> assign(:confirm, action) |> assign(:release_error, nil)}
  end

  @impl true
  def handle_event("dismiss", _params, socket) do
    {:noreply, assign(socket, :confirm, nil)}
  end

  @impl true
  def handle_event("delete_draft", _params, socket) do
    case Invoicing.delete_draft(socket.assigns.invoice) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "Draft deleted. Its time entries can be billed again.")
         |> push_navigate(to: ~p"/admin/invoices")}

      {:error, _} ->
        {:noreply, reload(socket, "Only drafts can be deleted.")}
    end
  end

  @impl true
  def handle_event("cancel_invoice", _params, socket) do
    case Invoicing.cancel_invoice(socket.assigns.invoice) do
      {:ok, invoice} ->
        {:noreply,
         socket
         |> assign_invoice(invoice)
         |> assign(:confirm, nil)
         |> put_flash(
           :info,
           "Invoice #{invoice.number} cancelled. Its time entries can be billed again."
         )}

      {:error, _} ->
        {:noreply, reload(socket, "Only issued invoices can be cancelled.")}
    end
  end

  # Only with the box ticked that the client never received the invoice.
  @impl true
  def handle_event("release_number", params, socket) do
    if get_in(params, ["release", "never_sent"]) == "true" do
      case Invoicing.release_number(socket.assigns.invoice) do
        {:ok, invoice} ->
          {:noreply,
           socket
           |> assign_invoice(invoice)
           |> assign(:confirm, nil)
           |> put_flash(
             :info,
             "Number #{invoice.number} released. The corrected invoice can use it again."
           )}

        {:error, :paid} ->
          {:noreply,
           reload(
             socket,
             "This invoice was marked as paid, so it keeps its number."
           )}

        {:error, :already_released} ->
          {:noreply, reload(socket, "The number of this invoice was released already.")}

        {:error, _} ->
          {:noreply, reload(socket, "Only the number of a cancelled invoice can be released.")}
      end
    else
      {:noreply,
       assign(
         socket,
         :release_error,
         "Tick the box to confirm that the client never received this invoice."
       )}
    end
  end

  @impl true
  def handle_event("undo_number_release", _params, socket) do
    case Invoicing.undo_number_release(socket.assigns.invoice) do
      {:ok, invoice} ->
        {:noreply,
         socket
         |> assign_invoice(invoice)
         |> put_flash(:info, "Invoice #{invoice.number} keeps its number again.")}

      {:error, :reused} ->
        {:noreply,
         reload(
           socket,
           "Another invoice carries number #{socket.assigns.invoice.number} now, so it stays released."
         )}

      {:error, _} ->
        {:noreply, reload(socket, "The number of this invoice is not released.")}
    end
  end

  @impl true
  def handle_event("mark_paid", %{"payment" => params}, socket) do
    case Invoicing.mark_paid(socket.assigns.invoice, params) do
      {:ok, invoice} ->
        {:noreply,
         socket
         |> assign_invoice(invoice)
         |> put_flash(
           :info,
           "Invoice #{invoice.number} marked as paid on #{Format.date(invoice.paid_on)}."
         )}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :payment_form, to_form(changeset, as: :payment))}

      {:error, _} ->
        {:noreply, reload(socket, "Only issued invoices can be marked as paid.")}
    end
  end

  @impl true
  def handle_event("edit_payment", _params, socket) do
    form =
      socket.assigns.invoice
      |> Invoicing.change_payment(socket.assigns.today)
      |> to_form(as: :payment)

    {:noreply, assign(socket, :payment_form, form)}
  end

  @impl true
  def handle_event("cancel_payment_edit", _params, socket) do
    {:noreply,
     assign(socket, :payment_form, payment_form(socket.assigns.invoice, socket.assigns.today))}
  end

  @impl true
  def handle_event("mark_unpaid", _params, socket) do
    case Invoicing.mark_unpaid(socket.assigns.invoice) do
      {:ok, invoice} ->
        {:noreply,
         socket
         |> assign_invoice(invoice)
         |> put_flash(:info, "The payment date of invoice #{invoice.number} was removed.")}

      {:error, _} ->
        {:noreply, reload(socket, "Only issued invoices can be marked as paid.")}
    end
  end

  defp assign_issue_form(socket, changeset) do
    date = Ecto.Changeset.get_field(changeset, :invoice_date)

    params = %{
      "number" => to_string(Ecto.Changeset.get_field(changeset, :number)),
      "invoice_date" => date && Date.to_iso8601(date)
    }

    socket
    |> assign(:issue_form, to_form(changeset, as: :issue))
    |> assign(:issue_warnings, Invoicing.issue_warnings(socket.assigns.invoice, params))
  end

  # Errors of the issue that have no field in the form, e.g. a missing template.
  defp other_errors(form) do
    for {field, error} <- form.source.errors, field not in [:number, :invoice_date] do
      "#{Phoenix.Naming.humanize(field)} #{translate_error(error)}"
    end
  end

  defp day(datetime), do: LocalTime.strftime(datetime, "%Y-%m-%d")

  defp status_name(%{status: "cancelled"}), do: "cancelled invoice"
  defp status_name(_invoice), do: "invoice"

  # The invoice was changed in another tab. A deleted draft leaves the page.
  defp reload(socket, message) do
    case Invoicing.get_invoice(socket.assigns.invoice.id) do
      nil ->
        socket
        |> put_flash(:error, "This draft was deleted in the meantime.")
        |> push_navigate(to: ~p"/admin/invoices")

      invoice ->
        socket
        |> assign_invoice(invoice)
        |> assign(:issue_form, nil)
        |> assign(:confirm, nil)
        |> put_flash(:error, message)
    end
  end

  defp period_label(invoice), do: Format.period_label(invoice.period_start, invoice.period_end)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="flex items-start justify-between flex-wrap gap-3 print:hidden">
        <div>
          <.link navigate={~p"/admin/invoices"} class="text-sm text-base-content/60 hover:underline">
            ← Invoices
          </.link>
          <h1 class="text-2xl font-bold flex items-center gap-3">
            {@page_title} <.invoice_status status={@invoice.status} paid_on={@invoice.paid_on} />
          </h1>
          <p class="text-sm text-base-content/60">
            {period_label(@invoice)} · {Format.money(@invoice.gross_total)}
            <%= if @invoice.issued_at do %>
              · issued {LocalTime.strftime(@invoice.issued_at, "%Y-%m-%d")}
            <% end %>
            <%= if @invoice.paid_on do %>
              · paid {Calendar.strftime(@invoice.paid_on, "%Y-%m-%d")}
            <% end %>
          </p>
        </div>

        <div class="flex gap-2 flex-wrap">
          <%= if @invoice.status == "draft" do %>
            <.link
              id="edit-invoice"
              navigate={~p"/admin/invoices/#{@invoice}/edit"}
              class="btn btn-ghost btn-sm gap-2"
            >
              <.icon name="hero-pencil" class="size-4" /> Edit
            </.link>
            <button
              id="delete-invoice"
              phx-click="confirm"
              phx-value-action="delete"
              class="btn btn-ghost btn-sm gap-2 text-error"
            >
              <.icon name="hero-trash" class="size-4" /> Delete draft
            </button>
          <% end %>
          <%= if @invoice.status == "issued" do %>
            <button
              id="cancel-invoice"
              phx-click="confirm"
              phx-value-action="cancel"
              class="btn btn-ghost btn-sm gap-2 text-error"
            >
              <.icon name="hero-x-circle" class="size-4" /> Cancel invoice
            </button>
          <% end %>
          <button
            :if={releasable?(@invoice)}
            id="release-number"
            phx-click="confirm"
            phx-value-action="release"
            class="btn btn-ghost btn-sm gap-2"
          >
            <.icon name="hero-arrow-uturn-left" class="size-4" /> Release number
          </button>
          <%= if @invoice.status == "cancelled" do %>
            <.link
              id="correct-invoice"
              navigate={~p"/admin/invoices/new?#{[from: @invoice.id]}"}
              class="btn btn-ghost btn-sm gap-2"
            >
              <.icon name="hero-arrow-path" class="size-4" /> Create corrected invoice
            </.link>
          <% else %>
            <.link
              id="copy-invoice"
              navigate={~p"/admin/invoices/new?#{[from: @invoice.id]}"}
              class="btn btn-ghost btn-sm gap-2"
            >
              <.icon name="hero-document-duplicate" class="size-4" /> New invoice like this
            </.link>
          <% end %>
          <a
            id="print-link"
            href={~p"/admin/invoices/#{@invoice}/print"}
            target="_blank"
            class={[
              "btn btn-sm gap-2",
              if(@invoice.status == "issued", do: "btn-primary", else: "btn-ghost")
            ]}
          >
            <.icon name="hero-printer" class="size-4" /> Print / PDF
          </a>
          <button
            :if={@invoice.status == "draft"}
            id="issue-invoice"
            phx-click="show_issue"
            class="btn btn-primary btn-sm gap-2"
            disabled={is_nil(@invoice.template)}
          >
            <.icon name="hero-check-badge" class="size-4" /> Issue invoice
          </button>
        </div>
      </div>

      <div
        :if={@invoice.status == "draft" && is_nil(@invoice.template)}
        role="alert"
        class="alert alert-warning print:hidden"
      >
        <.icon name="hero-exclamation-triangle" class="size-5" />
        <span>
          The letter template of this draft was deleted. Edit the draft and pick another one.
        </span>
      </div>

      <p :if={@invoice.status == "draft"} class="text-sm text-base-content/60 print:hidden">
        This is a draft. It has no number yet and can still be changed. Issuing it assigns the
        invoice number and freezes the letter.
      </p>

      <p :if={@invoice.status == "issued"} class="text-sm text-base-content/60 print:hidden">
        Issued invoices can no longer be changed. Keep the PDF you send to the client for 8 years.
      </p>

      <div
        :if={@invoice.status == "issued"}
        id="payment"
        class="card bg-base-100 shadow print:hidden"
      >
        <div class="card-body p-4">
          <%= if @payment_form do %>
            <.form
              for={@payment_form}
              id="payment-form"
              phx-submit="mark_paid"
              novalidate
              class="flex flex-wrap items-end gap-x-4 gap-y-2"
            >
              <div class="flex-1 min-w-60 mb-2">
                <p class="font-medium">
                  {if @invoice.paid_on, do: "Change the payment date", else: "Not paid yet"}
                </p>
                <p class="text-sm text-base-content/60">
                  Record the day the payment came in. The annual report counts the invoice
                  in the year of that day, as the EÜR does.
                </p>
              </div>
              <div class="w-44">
                <.input
                  field={@payment_form[:paid_on]}
                  type="date"
                  label="Paid on"
                  max={Date.to_iso8601(@today)}
                />
              </div>
              <div class="flex gap-2 mb-2">
                <button
                  :if={@invoice.paid_on}
                  type="button"
                  phx-click="cancel_payment_edit"
                  class="btn btn-ghost btn-sm"
                >
                  Cancel
                </button>
                <button
                  id="mark-paid"
                  type="submit"
                  class="btn btn-primary btn-sm gap-2"
                  phx-disable-with="Saving..."
                >
                  <.icon name="hero-check-circle" class="size-4" /> Mark as paid
                </button>
              </div>
            </.form>
          <% else %>
            <div class="flex flex-wrap items-center gap-3">
              <.icon name="hero-check-circle" class="size-5 text-success" />
              <p id="paid-on" class="flex-1 min-w-60">
                Paid on <span class="font-medium">{Format.date(@invoice.paid_on)}</span>.
                The annual report counts it in {@invoice.paid_on.year}.
              </p>
              <button id="change-payment" phx-click="edit_payment" class="btn btn-ghost btn-sm gap-2">
                <.icon name="hero-pencil" class="size-4" /> Change date
              </button>
              <button id="mark-unpaid" phx-click="mark_unpaid" class="btn btn-ghost btn-sm gap-2">
                <.icon name="hero-arrow-uturn-left" class="size-4" /> Not paid
              </button>
            </div>
          <% end %>
        </div>
      </div>

      <div
        :if={@invoice.status == "cancelled"}
        id="cancelled-note"
        role="alert"
        class="alert print:hidden"
      >
        <.icon name="hero-information-circle" class="size-5" />
        <div class="flex-1">
          <p>
            This invoice was cancelled on {LocalTime.strftime(@invoice.cancelled_at, "%Y-%m-%d")}.
            <%= if Invoice.number_released?(@invoice) do %>
              Its time entries can be billed on a new invoice.
            <% else %>
              It keeps its number. Its time entries can be billed on a new invoice.
            <% end %>
            <%= if @invoice.paid_on do %>
              It was marked as paid on {Calendar.strftime(@invoice.paid_on, "%Y-%m-%d")}; as a
              cancelled invoice it no longer counts in the annual report. As it was marked as
              paid, its number stays with it.
            <% end %>
          </p>
          <p :if={releasable?(@invoice)} class="text-sm mt-1">
            If the client never received it, for example because you noticed a mistake before
            sending it, you can release its number for the corrected invoice.
          </p>
          <%= if Invoice.number_released?(@invoice) do %>
            <p id="number-released" class="text-sm mt-1">
              Its number {@invoice.number} was released on {day(@invoice.number_released_at)},
              as the client never received it.
              <%= if @number_now_used_by do %>
                It is now carried by
                <.link
                  id="number-now-used-by"
                  navigate={~p"/admin/invoices/#{@number_now_used_by}"}
                  class="font-medium hover:underline"
                >
                  {status_name(@number_now_used_by)} {@number_now_used_by.number}
                </.link>
                of {Calendar.strftime(@number_now_used_by.invoice_date, "%Y-%m-%d")}.
              <% else %>
                The next invoice you issue can use it again.
              <% end %>
            </p>
          <% end %>
        </div>
        <button
          :if={Invoice.number_released?(@invoice) && is_nil(@number_now_used_by)}
          id="undo-number-release"
          phx-click="undo_number_release"
          class="btn btn-ghost btn-sm"
        >
          Undo release
        </button>
      </div>

      <div class="overflow-x-auto rounded-box bg-base-300 p-4 sm:p-8 print:overflow-visible print:bg-transparent print:p-0">
        <.letter letter={@letter} />
      </div>

      <%= if @issue_form do %>
        <div class="modal modal-open">
          <div class="modal-box">
            <h3 class="font-bold text-lg mb-2">Issue invoice</h3>
            <p class="text-sm text-base-content/70 mb-4">
              The invoice gets its number and can no longer be edited, only cancelled.
            </p>
            <p id="last-issued" class="text-sm mb-3">
              <%= if @last_issued do %>
                Last invoice: <span class="font-mono">{@last_issued.number}</span>
                of {Calendar.strftime(@last_issued.invoice_date, "%Y-%m-%d")}
                <%= if Invoice.number_released?(@last_issued) do %>
                  (cancelled, number released)
                <% end %>
              <% else %>
                This is the first invoice in the app. Enter the number that follows your
                last invoice, so your numbering continues without gaps.
              <% end %>
            </p>
            <p :if={@released_numbers != []} id="released-numbers" class="text-sm mb-3">
              Released by a cancelled invoice the client never received:
              <span class="font-mono">{Enum.join(@released_numbers, ", ")}</span>
            </p>
            <.form
              for={@issue_form}
              id="issue-form"
              phx-change="validate_issue"
              phx-submit="issue"
            >
              <.input field={@issue_form[:number]} label="Invoice number" required />
              <.input
                field={@issue_form[:invoice_date]}
                type="date"
                label="Invoice date"
                required
              />
              <p :if={@invoice.due_date} class="text-xs text-base-content/60 -mt-1 mb-2">
                The due date moves with the invoice date.
              </p>
              <p :for={message <- other_errors(@issue_form)} class="text-sm text-error">
                {message}
              </p>
              <div :if={@issue_warnings != []} id="issue-warnings" class="alert alert-warning mt-2">
                <.icon name="hero-exclamation-triangle" class="size-5" />
                <ul class="text-sm">
                  <li :for={warning <- @issue_warnings}>{warning}</li>
                </ul>
              </div>
              <div class="modal-action">
                <button type="button" phx-click="cancel_issue" class="btn btn-ghost">Cancel</button>
                <button type="submit" class="btn btn-primary" phx-disable-with="Issuing...">
                  Issue invoice
                </button>
              </div>
            </.form>
          </div>
          <div class="modal-backdrop" phx-click="cancel_issue"></div>
        </div>
      <% end %>

      <%= if @confirm do %>
        <div class="modal modal-open">
          <div class="modal-box">
            <%= if @confirm == "release" do %>
              <h3 class="font-bold text-lg mb-2">Release number {@invoice.number}?</h3>
              <p class="text-sm text-base-content/70">
                Only if the client never received this invoice, for example because you noticed
                a mistake before sending it. A number the client already has must not be given
                to a second invoice.
              </p>
              <p class="text-sm text-base-content/70 mt-2">
                The cancelled invoice stays in the list with its number, marked as released, and
                the next invoice you issue can use the number again.
              </p>
              <.form
                for={%{}}
                as={:release}
                id="release-form"
                phx-submit="release_number"
                class="mt-4"
              >
                <.input
                  type="checkbox"
                  id="release-never-sent"
                  name="release[never_sent]"
                  value={false}
                  label={"The client never received invoice #{@invoice.number}"}
                  errors={List.wrap(@release_error)}
                />
                <div class="modal-action">
                  <button type="button" phx-click="dismiss" class="btn btn-ghost">
                    Keep number
                  </button>
                  <button id="confirm-release" type="submit" class="btn btn-primary">
                    Release number
                  </button>
                </div>
              </.form>
            <% end %>
            <%= if @confirm == "delete" do %>
              <h3 class="font-bold text-lg mb-2">Delete this draft?</h3>
              <p class="text-sm text-base-content/70">
                Its time entries become available for other invoices again.
              </p>
              <div class="modal-action">
                <button phx-click="dismiss" class="btn btn-ghost">Keep draft</button>
                <button id="confirm-delete" phx-click="delete_draft" class="btn btn-error">
                  Delete draft
                </button>
              </div>
            <% end %>
            <%= if @confirm == "cancel" do %>
              <h3 class="font-bold text-lg mb-2">Cancel invoice {@invoice.number}?</h3>
              <p class="text-sm text-base-content/70">
                The invoice stays in the list as cancelled and keeps its number, so your
                numbering has no gaps. Its time entries can then be billed on a new invoice.
                If the client already received it, tell them in writing that it is cancelled.
              </p>
              <p :if={is_nil(@invoice.paid_on)} class="text-sm text-base-content/70 mt-2">
                If the client never received it, you can release its number afterwards, so the
                corrected invoice gets the same number.
              </p>
              <p
                :if={@invoice.paid_on}
                id="cancel-paid-note"
                class="text-sm text-base-content/70 mt-2"
              >
                It is marked as paid on {Format.date(@invoice.paid_on)}. Once cancelled it no
                longer counts in the annual report, so record the payment on the corrected
                invoice. A paid invoice keeps its number: if the client never received it,
                remove the payment date (Not paid) before cancelling, so the number can be
                released.
              </p>
              <div class="modal-action">
                <button phx-click="dismiss" class="btn btn-ghost">Keep invoice</button>
                <button id="confirm-cancel" phx-click="cancel_invoice" class="btn btn-error">
                  Cancel invoice
                </button>
              </div>
            <% end %>
          </div>
          <div class="modal-backdrop" phx-click="dismiss"></div>
        </div>
      <% end %>
    </div>
    """
  end
end
