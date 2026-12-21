defmodule PotionZeitgeist.InvoicingTest do
  use PotionZeitgeist.DataCase, async: true

  import PotionZeitgeist.Fixtures

  alias PotionZeitgeist.{Accounts, Invoicing, TimeTracking}
  alias PotionZeitgeist.Invoicing.{Invoice, InvoiceItem, InvoiceTemplate}

  setup do
    user = user_fixture(%{"name" => "Michael"})
    website = project_fixture(%{"name" => "Website"})
    app = project_fixture(%{"name" => "App"})

    entries = [
      entry_fixture(user, "2026-10-01 08:00:00", "2026-10-01 12:00:00", website),
      entry_fixture(user, "2026-10-02 08:00:00", "2026-10-02 09:30:00", website),
      entry_fixture(user, "2026-10-02 10:00:00", "2026-10-02 11:00:00", app)
    ]

    %{user: user, website: website, app: app, entries: entries, template: template_fixture()}
  end

  describe "billable entries" do
    test "only completed entries of the month that are not invoiced", ctx do
      entry_fixture(ctx.user, "2026-09-30 08:00:00", "2026-09-30 09:00:00")
      entry_fixture(ctx.user, "2026-11-01 00:00:00", "2026-11-01 01:00:00")
      entry_fixture(ctx.user, "2026-10-20 08:00:00", nil)

      assert ids(Invoicing.billable_entries(~D[2026-10-15])) == ids(ctx.entries)
      assert Invoicing.running_entry_count(~D[2026-10-01]) == 1

      [first | rest] = ctx.entries
      draft = draft_fixture(ctx.template, [first])

      assert ids(Invoicing.billable_entries(~D[2026-10-01])) == ids(rest)
      # The draft being edited still sees its own entries.
      assert ids(Invoicing.billable_entries(~D[2026-10-01], draft)) == ids(ctx.entries)
    end

    test "months begin at midnight in the app's time zone", ctx do
      # 00:30 on 1 October in Berlin (summer time, UTC+2) and 00:30 on
      # 1 November (winter time, UTC+1): in UTC both are still the month before.
      october = entry_fixture(ctx.user, "2026-09-30 22:30:00", "2026-09-30 23:30:00")
      november = entry_fixture(ctx.user, "2026-10-31 23:30:00", "2026-11-01 00:30:00")
      entry_fixture(ctx.user, "2026-10-31 23:45:00", nil)

      assert ids(Invoicing.billable_entries(~D[2026-10-01])) == ids([october | ctx.entries])
      assert ids(Invoicing.billable_entries(~D[2026-11-01])) == [november.id]
      assert Invoicing.billable_entries(~D[2026-09-01]) == []
      assert Invoicing.running_entry_count(~D[2026-10-01]) == 0
      assert Invoicing.running_entry_count(~D[2026-11-01]) == 1

      assert [{~D[2026-11-01], 60}, {~D[2026-10-01], 450}] =
               Invoicing.month_choices(~D[2026-11-05])

      # The time sheet shows the day in Berlin.
      draft = draft_fixture(ctx.template, [october])
      assert [%{date: ~D[2026-10-01], minutes: 60}] = Invoicing.list_invoice_entries(draft)
    end

    test "month choices list months with unbilled time", ctx do
      entry_fixture(ctx.user, "2026-07-10 08:00:00", "2026-07-10 08:30:00")

      assert [{~D[2026-11-01], 0}, {~D[2026-10-01], 390}, {~D[2026-07-01], 30}] =
               Invoicing.month_choices(~D[2026-11-05])

      # The month the form shows is always one of the choices.
      assert {~D[2026-04-01], 0} in Invoicing.month_choices(~D[2026-11-05], nil, ~D[2026-04-01])
    end

    test "a service period of any days, also across months", ctx do
      [_first | rest] = ctx.entries
      # 08:00 UTC is 09:00 in Berlin in November.
      november = entry_fixture(ctx.user, "2026-11-03 08:00:00", "2026-11-03 09:00:00")
      entry_fixture(ctx.user, "2026-11-04 08:00:00", "2026-11-04 09:00:00")
      entry_fixture(ctx.user, "2026-11-03 10:00:00", nil)

      period = {~D[2026-10-02], ~D[2026-11-03]}
      assert ids(Invoicing.billable_entries(period)) == ids(rest ++ [november])
      assert Invoicing.running_entry_count(period) == 1
      assert Invoicing.running_entry_count({~D[2026-10-02], ~D[2026-11-02]}) == 0
      assert Invoicing.billable_entries({~D[2026-10-03], ~D[2026-11-02]}) == []

      # Flat hours count for every period with days in their month.
      september = flat_booking_fixture(ctx.user, "2026-09-01", "10")
      october = flat_booking_fixture(ctx.user, "2026-10-01", "20")
      december = flat_booking_fixture(ctx.user, "2026-12-01", "30")

      assert ids(Invoicing.billable_bookings(period)) == [october.id]

      assert ids(Invoicing.billable_bookings({~D[2026-09-30], ~D[2026-12-01]})) ==
               [september.id, october.id, december.id]

      assert Invoicing.billable_bookings({~D[2026-11-01], ~D[2026-11-30]}) == []
    end
  end

  describe "drafts" do
    test "bill a service period other than a whole month", ctx do
      [first | rest] = ctx.entries

      november =
        entry_fixture(ctx.user, "2026-11-03 08:00:00", "2026-11-03 09:00:00", ctx.website)

      params =
        draft_params(ctx.template, rest ++ [november], %{
          "month" => "",
          "period_start" => "2026-10-02",
          "period_end" => "2026-11-03"
        })

      assert {:ok, draft} = Invoicing.create_draft(params)
      assert {draft.period_start, draft.period_end} == {~D[2026-10-02], ~D[2026-11-03]}
      assert Enum.sort(Invoicing.entry_ids(draft)) == Enum.sort(ids(rest ++ [november]))
      assert {"Leistungszeitraum", "02.10.2026 – 03.11.2026"} in Invoicing.letter(draft).info

      assert %{"month" => "", "period_start" => "2026-10-02", "period_end" => "2026-11-03"} =
               Invoicing.edit_invoice_params(draft)

      # An entry before the period cannot be billed with it.
      assert {:error, changeset} =
               Invoicing.create_draft(%{params | "entry_ids" => [to_string(first.id)]})

      assert %{entries: [_]} = errors_on(changeset)

      # Without a period the whole month is billed.
      draft = draft_fixture(ctx.template, [first])
      assert {draft.period_start, draft.period_end} == {~D[2026-10-01], ~D[2026-10-31]}
      assert Invoicing.edit_invoice_params(draft)["month"] == "2026-10"
    end

    test "the service period needs both days in order", ctx do
      params = draft_params(ctx.template, ctx.entries)
      with_period = &Map.merge(params, %{"period_start" => &1, "period_end" => &2})

      assert {:error, changeset} =
               Invoicing.create_draft(with_period.("2026-10-31", "2026-10-01"))

      errors = errors_on(changeset)
      assert errors.period_end == ["must not be before the start of the service period"]
      # No entries are looked for without a valid period, so they are not
      # reported as gone.
      refute Map.has_key?(errors, :entries)

      assert {:error, changeset} = Invoicing.create_draft(with_period.("", "2026-10-31"))
      assert %{period_start: ["can't be blank"]} = errors_on(changeset)

      # A year still being typed into a date field.
      assert {:error, changeset} =
               Invoicing.create_draft(with_period.("0202-10-01", "2026-10-31"))

      assert %{period_start: ["is not a valid date"]} = errors_on(changeset)

      # One day is a period too.
      assert {:ok, draft} =
               Invoicing.create_draft(%{
                 with_period.("2026-10-02", "2026-10-02")
                 | "entry_ids" => ctx.entries |> tl() |> Enum.map(&to_string(&1.id))
               })

      assert {"Leistungszeitraum", "02.10.2026"} in Invoicing.letter(draft).info
    end

    test "bill the selected entries per project at one rate", ctx do
      draft = draft_fixture(ctx.template, ctx.entries, %{"hourly_rate" => "85,5"})

      assert draft.status == "draft"
      assert draft.number == nil
      assert draft.period_start == ~D[2026-10-01]
      assert draft.period_end == ~D[2026-10-31]

      assert [
               %{position: 1, description: "App", minutes: 60} = app,
               %{position: 2, description: "Website", minutes: 330} = website
             ] = draft.items

      assert Decimal.equal?(app.amount, Decimal.new("85.50"))
      assert Decimal.equal?(website.hours, Decimal.new("5.50"))
      assert Decimal.equal?(website.amount, Decimal.new("470.25"))
      assert Decimal.equal?(draft.gross_total, Decimal.new("555.75"))
      assert Decimal.equal?(draft.vat_rate, 0)
    end

    test "bill per project rates and descriptions", ctx do
      params =
        draft_params(ctx.template, ctx.entries, %{
          "rate_mode" => "per_project",
          "hourly_rate" => "",
          "rates" => %{to_string(ctx.website.id) => "100", to_string(ctx.app.id) => "50"},
          "descriptions" => %{to_string(ctx.website.id) => "Website-Relaunch"}
        })

      missing = put_in(params, ["rates", to_string(ctx.app.id)], "")
      assert {:error, changeset} = Invoicing.create_draft(missing)

      assert %{rates: ["enter an hourly rate above 0 and below 100,000,000 for every project"]} =
               errors_on(changeset)

      assert {:ok, draft} = Invoicing.create_draft(params)
      assert [%{description: "App"} = app, %{description: "Website-Relaunch"} = web] = draft.items
      assert Decimal.equal?(app.amount, Decimal.new("50.00"))
      assert Decimal.equal?(web.amount, Decimal.new("550.00"))
    end

    test "with VAT", ctx do
      params =
        draft_params(ctx.template, ctx.entries, %{"tax_mode" => "standard", "vat_rate" => ""})

      assert {:error, changeset} = Invoicing.create_draft(params)
      assert %{vat_rate: [_]} = errors_on(changeset)

      draft =
        draft_fixture(ctx.template, ctx.entries, %{"tax_mode" => "standard", "vat_rate" => "19"})

      assert Decimal.equal?(draft.net_total, Decimal.new("520.00"))
      assert Decimal.equal?(draft.vat_total, Decimal.new("98.80"))
      assert Decimal.equal?(draft.gross_total, Decimal.new("618.80"))
    end

    test "read only the rate fields of the chosen modes", ctx do
      # The form keeps what was typed into fields it no longer shows.
      draft =
        draft_fixture(ctx.template, ctx.entries, %{
          "rate_mode" => "per_project",
          "hourly_rate" => "85 €",
          "rates" => %{to_string(ctx.website.id) => "100", to_string(ctx.app.id) => "50"},
          "tax_mode" => "small_business",
          "vat_rate" => "19 %"
        })

      assert draft.hourly_rate == nil
      assert Decimal.equal?(draft.vat_rate, 0)

      # A single rate cleared later is a missing rate, not a crash.
      :ok = Invoicing.delete_draft(draft)
      single = draft_fixture(ctx.template, ctx.entries)

      assert {:error, changeset} =
               Invoicing.update_draft(
                 single,
                 draft_params(ctx.template, ctx.entries, %{"hourly_rate" => ""})
               )

      assert %{hourly_rate: ["is needed for one rate for all"]} = errors_on(changeset)
    end

    test "store the VAT rate with two decimals and compute with that rate", ctx do
      draft =
        draft_fixture(ctx.template, ctx.entries, %{
          "tax_mode" => "standard",
          "vat_rate" => "7,125"
        })

      assert Decimal.equal?(draft.vat_rate, Decimal.new("7.13"))
      # 520.00 net at 7.13 %
      assert Decimal.equal?(draft.vat_total, Decimal.new("37.08"))

      # The live summary shows the same rate and amounts.
      preview =
        Invoicing.preview(Invoicing.billable_entries(~D[2026-10-01], draft), [], %{
          "tax_mode" => "standard",
          "vat_rate" => "7,125",
          "hourly_rate" => "80"
        })

      assert Decimal.equal?(preview.vat_rate, draft.vat_rate)
      assert Decimal.equal?(preview.totals.gross, draft.gross_total)

      for {rate, message} <- [
            {"99,999", "must be less than 100"},
            {"0,001", "is needed when charging VAT"},
            {"19 %", "is invalid"},
            {"inf", "is invalid"},
            {"1e2", "is invalid"}
          ] do
        params =
          draft_params(ctx.template, ctx.entries, %{"tax_mode" => "standard", "vat_rate" => rate})

        assert {:error, changeset} = Invoicing.create_draft(params)
        assert %{vat_rate: [^message]} = errors_on(changeset)
      end
    end

    test "reject rates and totals too large to store", ctx do
      rates = %{to_string(ctx.website.id) => "100000000", to_string(ctx.app.id) => "50"}

      assert {:error, changeset} =
               Invoicing.create_draft(
                 draft_params(ctx.template, ctx.entries, %{
                   "rate_mode" => "per_project",
                   "rates" => rates
                 })
               )

      assert %{rates: [_]} = errors_on(changeset)

      for rate <- ["100000000", "inf", "NaN", "1e400000000", String.duplicate("9", 35)] do
        assert {:error, changeset} =
                 Invoicing.create_draft(
                   draft_params(ctx.template, ctx.entries, %{"hourly_rate" => rate})
                 )

        assert %{hourly_rate: [_]} = errors_on(changeset)
      end

      # 200 hours at almost 100 million an hour is more than an amount column holds.
      long = entry_fixture(ctx.user, "2026-10-03 00:00:00", "2026-10-11 08:00:00")

      assert {:error, changeset} =
               Invoicing.create_draft(
                 draft_params(ctx.template, [long], %{"hourly_rate" => "99999999"})
               )

      assert %{rates: ["the total is too large for one invoice"]} = errors_on(changeset)
    end

    test "take long item texts", ctx do
      text = String.duplicate("Entwicklung und Betreuung ", 20)

      draft =
        draft_fixture(ctx.template, ctx.entries, %{
          "descriptions" => %{to_string(ctx.website.id) => text}
        })

      assert Enum.any?(draft.items, &(&1.description == String.trim(text)))
    end

    test "report a template deleted in the meantime on the template field", ctx do
      {:ok, _} = Invoicing.delete_template(ctx.template)

      assert {:error, changeset} =
               Invoicing.create_draft(draft_params(ctx.template, ctx.entries))

      assert %{template_id: ["was deleted, pick another one"]} = errors_on(changeset)
    end

    test "deleted elsewhere cannot be saved, issued or deleted again", ctx do
      draft = draft_fixture(ctx.template, ctx.entries)
      assert :ok = Invoicing.delete_draft(draft)

      assert Invoicing.get_invoice(draft.id) == nil
      assert {:error, :not_found} = Invoicing.delete_draft(draft)

      assert {:error, :not_found} =
               Invoicing.update_draft(draft, draft_params(ctx.template, ctx.entries))

      assert {:error, :not_found} =
               Invoicing.issue_invoice(draft, %{"number" => "1", "invoice_date" => "2026-11-02"})
    end

    test "need entries or other items, a rate for time and a full recipient address", ctx do
      assert {:error, changeset} =
               Invoicing.create_draft(
                 draft_params(ctx.template, [], %{"hourly_rate" => "", "recipient" => "Kunde"})
               )

      errors = errors_on(changeset)

      assert errors.entries == [
               "select at least one time entry or flat hours, or add another item"
             ]

      # Without time to bill, no hourly rate is needed.
      refute Map.has_key?(errors, :hourly_rate)
      assert [_] = errors.recipient

      assert {:error, changeset} =
               Invoicing.create_draft(
                 draft_params(ctx.template, ctx.entries, %{"hourly_rate" => ""})
               )

      assert errors_on(changeset).hourly_rate == ["is needed for one rate for all"]
    end

    test "bill other items after the time, in their order", ctx do
      no_project = entry_fixture(ctx.user, "2026-10-03 08:00:00", "2026-10-03 09:00:00")

      draft =
        draft_fixture(ctx.template, [no_project | ctx.entries], %{
          "tax_mode" => "standard",
          "vat_rate" => "19",
          "manual_items" => %{
            "0" => %{
              "description" => "Netzwerkkabel",
              "quantity" => "3",
              "unit" => "Stk.",
              "unit_price" => "4,50"
            },
            "1" => %{"description" => "", "quantity" => " ", "unit" => "", "unit_price" => ""},
            "2" => %{
              "description" => "Einrichtung Router",
              "quantity" => "1",
              "unit" => "",
              "unit_price" => "49"
            }
          }
        })

      assert [
               %{kind: "time", position: 1, description: "App"},
               %{kind: "time", position: 2, description: "Website"},
               %{kind: "time", position: 3, description: "Dienstleistungen", project_id: nil},
               %{kind: "manual", position: 4, description: "Netzwerkkabel", unit: "Stk."} = cable,
               %{kind: "manual", position: 5, description: "Einrichtung Router", unit: nil} =
                 setup
             ] = draft.items

      assert cable.minutes == nil and cable.hours == nil and cable.hourly_rate == nil
      assert Decimal.equal?(cable.quantity, 3)
      assert Decimal.equal?(cable.unit_price, Decimal.new("4.50"))
      assert Decimal.equal?(cable.amount, Decimal.new("13.50"))
      assert Decimal.equal?(setup.amount, Decimal.new("49.00"))

      # 7.5 hours at 80 plus 62.50 for the other items, with 19 % VAT on all.
      assert Decimal.equal?(draft.net_total, Decimal.new("662.50"))
      assert Decimal.equal?(draft.vat_total, Decimal.new("125.88"))
      assert Decimal.equal?(draft.gross_total, Decimal.new("788.38"))

      letter = Invoicing.letter(draft)
      assert letter.item_columns == :quantity
      assert %{quantity: "3", unit: "Stk.", price: "4,50 €"} = Enum.at(letter.items, 3)
      assert %{quantity: "1,00", unit: "Std.", price: "80,00 €"} = Enum.at(letter.items, 2)

      # The time sheet and the next invoice keep the text of the time
      # without a project; the other items belong to no project.
      descriptions = Enum.map(Invoicing.list_invoice_entries(draft), & &1.description)
      assert "Dienstleistungen" in descriptions
      refute "Einrichtung Router" in descriptions

      assert Invoicing.new_invoice_params(~D[2026-12-03])["descriptions"]["none"] ==
               "Dienstleistungen"
    end

    test "can bill other items only, without an hourly rate", ctx do
      params =
        draft_params(ctx.template, [], %{
          "hourly_rate" => "",
          "manual_items" => [
            %{
              "description" => "Router",
              "quantity" => "1",
              "unit" => "Stk.",
              "unit_price" => "89,90"
            }
          ]
        })

      assert {:ok, draft} = Invoicing.create_draft(params)
      assert [%{kind: "manual", position: 1, description: "Router"}] = draft.items
      assert draft.hourly_rate == nil
      assert Decimal.equal?(draft.gross_total, Decimal.new("89.90"))
      assert Invoicing.entry_ids(draft) == []

      letter = Invoicing.letter(draft)
      assert letter.timesheet == nil
      assert [%{quantity: "1", unit: "Stk.", amount: "89,90 €"}] = letter.items

      assert {:ok, invoice} =
               Invoicing.issue_invoice(draft, %{
                 "number" => "2026-001",
                 "invoice_date" => "2026-11-04"
               })

      assert invoice.status == "issued"
      assert [%{kind: "manual"}] = invoice.items
    end

    test "report other items that are not complete", ctx do
      params =
        draft_params(ctx.template, ctx.entries, %{
          "manual_items" => [
            %{"id" => "a", "description" => "Router", "quantity" => "", "unit_price" => "89"},
            %{"id" => "b", "description" => "Kabel", "quantity" => "2", "unit_price" => "abc"}
          ]
        })

      assert {:error, changeset} = Invoicing.create_draft(params)
      assert %{manual_items: ["complete or remove the items marked below"]} = errors_on(changeset)
      assert Invoicing.list_invoices() == []

      assert %{
               manual_errors: %{
                 "a" => %{"quantity" => "enter a quantity"},
                 "b" => %{"unit_price" => "enter a price of at least 0 and below 100,000,000"}
               },
               items: []
             } = Invoicing.preview([], [], params)

      # Other items too large for one invoice are refused like time.
      params =
        draft_params(ctx.template, [], %{
          "manual_items" => [
            %{"description" => "A", "quantity" => "99", "unit_price" => "99999999"},
            %{"description" => "B", "quantity" => "99", "unit_price" => "99999999"}
          ]
        })

      assert {:error, changeset} = Invoicing.create_draft(params)
      assert %{rates: ["the total is too large for one invoice"]} = errors_on(changeset)
    end

    test "keep their other items when edited, and a corrected invoice bills them again", ctx do
      draft =
        draft_fixture(ctx.template, ctx.entries, %{
          "manual_items" => [
            %{"description" => "Kabel", "quantity" => "2,5", "unit" => "m", "unit_price" => "1,2"}
          ]
        })

      params = Invoicing.edit_invoice_params(draft)

      assert [
               %{
                 "description" => "Kabel",
                 "quantity" => "2,5",
                 "unit" => "m",
                 "unit_price" => "1,20"
               }
             ] =
               params["manual_items"]

      assert {:ok, again} = Invoicing.update_draft(draft, params)
      assert items(again) == items(draft)

      # A new invoice like this one does not bill the material again.
      assert Invoicing.new_invoice_params(~D[2026-12-03], again)["manual_items"] == []

      {:ok, issued} =
        Invoicing.issue_invoice(again, %{"number" => "2026-001", "invoice_date" => "2026-11-04"})

      {:ok, cancelled} = Invoicing.cancel_invoice(issued)

      assert [%{"description" => "Kabel", "quantity" => "2,5"}] =
               Invoicing.manual_item_rows(cancelled)
    end

    test "the database keeps items of time and other items apart", ctx do
      %{items: [item | _]} = draft_fixture(ctx.template, ctx.entries)

      assert_raise Postgrex.Error, ~r/invoice_items_kind_valid/, fn ->
        Repo.update_all(from(it in InvoiceItem, where: it.id == ^item.id), set: [kind: "manual"])
      end
    end

    test "need a recipient that fits the address field of the letter", ctx do
      recipient = Enum.map_join(1..7, "\n", &"Zeile #{&1}")

      assert {:error, changeset} =
               Invoicing.create_draft(
                 draft_params(ctx.template, ctx.entries, %{"recipient" => recipient})
               )

      assert errors_on(changeset).recipient == [
               "has 7 lines, the address field has room for 6"
             ]

      six_lines = recipient |> String.split("\n") |> Enum.take(6) |> Enum.join("\n")

      assert {:ok, _invoice} =
               Invoicing.create_draft(
                 draft_params(ctx.template, ctx.entries, %{"recipient" => six_lines <> "\n"})
               )

      # Six lines, but the company name needs two lines in the address field.
      wrapping =
        Enum.join(
          [
            "Musterfirma Beratungsgesellschaft für Informationstechnologie mbH",
            "Abteilung Einkauf",
            "z. Hd. Frau Erika Musterfrau",
            "Hauptstraße 5",
            "10115 Berlin",
            "Deutschland"
          ],
          "\n"
        )

      assert {:error, changeset} =
               Invoicing.create_draft(
                 draft_params(ctx.template, ctx.entries, %{"recipient" => wrapping})
               )

      assert errors_on(changeset).recipient == [
               "takes 7 lines in the address field, which has room for 6: " <>
                 "line 1 is too long for one line"
             ]
    end

    test "need a recipient the invoice font can print", ctx do
      assert {:error, changeset} =
               Invoicing.create_draft(
                 draft_params(ctx.template, ctx.entries, %{
                   "recipient" => "Kunde GmbH 🚀\nWeg 2\n10115 Berlin"
                 })
               )

      assert errors_on(changeset).recipient == [
               "has characters the invoice font does not have: 🚀"
             ]
    end

    test "check the stored recipient with every save", ctx do
      draft = draft_fixture(ctx.template, ctx.entries)
      too_long = Enum.map_join(1..7, "\n", &"Zeile #{&1}")
      Repo.update_all(from(i in Invoice, where: i.id == ^draft.id), set: [recipient: too_long])
      draft = Invoicing.get_invoice!(draft.id)

      # The recipient is not changed, the stored one is checked.
      assert {:error, changeset} =
               Invoicing.update_draft(
                 draft,
                 draft_params(ctx.template, ctx.entries, %{"recipient" => too_long})
               )

      assert [_] = errors_on(changeset).recipient
    end

    test "need no due date, and a new invoice like one without has none either", ctx do
      draft = draft_fixture(ctx.template, ctx.entries, %{"due_date" => ""})
      assert draft.due_date == nil
      refute List.keymember?(Invoicing.letter(draft).info, "Fällig am", 0)

      assert {:ok, invoice} =
               Invoicing.issue_invoice(draft, %{
                 "number" => "2026-001",
                 "invoice_date" => "2026-11-04"
               })

      assert invoice.due_date == nil
      assert Invoicing.new_invoice_params(~D[2026-12-03], invoice)["due_date"] == ""
    end

    test "cannot bill time twice", ctx do
      draft_fixture(ctx.template, ctx.entries)

      assert {:error, changeset} =
               Invoicing.create_draft(draft_params(ctx.template, ctx.entries))

      assert %{entries: [message]} = errors_on(changeset)
      assert message =~ "no longer available"
    end

    test "can be edited and deleted, which frees their entries", ctx do
      [first, second, third] = ctx.entries
      draft = draft_fixture(ctx.template, [first, second])

      assert {:ok, draft} =
               Invoicing.update_draft(draft, draft_params(ctx.template, [second, third]))

      assert Enum.sort(Invoicing.entry_ids(draft)) == Enum.sort([second.id, third.id])
      assert ids(Invoicing.billable_entries(~D[2026-10-01])) == [first.id]

      assert :ok = Invoicing.delete_draft(draft)
      assert length(Invoicing.billable_entries(~D[2026-10-01])) == 3
    end

    test "lock their entries against changes", ctx do
      [first | _] = ctx.entries
      draft_fixture(ctx.template, [first])

      assert {:error, :invoiced} = TimeTracking.update_entry(first, %{"notes" => "x"})
      assert {:error, :invoiced} = TimeTracking.delete_entry(first)
      assert {:error, :invoiced} = TimeTracking.set_entry_project(first, nil)

      assert [true, false, false] =
               ctx.user.id
               |> TimeTracking.list_entries()
               |> Enum.sort_by(& &1.clock_in, NaiveDateTime)
               |> Enum.map(& &1.invoiced)
    end

    test "a stale clock-out or project switch cannot change an invoiced entry", ctx do
      # Running in one tab, finished on the entries page and invoiced since.
      stale = entry_fixture(ctx.user, "2026-10-05 08:00:00", nil)

      {:ok, finished} =
        TimeTracking.update_entry(stale, %{"clock_out" => ~N[2026-10-05 12:00:00]})

      draft_fixture(ctx.template, [finished])

      assert {:error, :not_clocked_in} = TimeTracking.clock_out(stale)
      assert {:error, :not_clocked_in} = TimeTracking.switch_project(stale, ctx.app.id)
      assert Repo.reload(finished).clock_out == ~N[2026-10-05 12:00:00]
    end
  end

  describe "issuing" do
    test "assigns the number, freezes the letter and keeps entries locked", ctx do
      draft = draft_fixture(ctx.template, ctx.entries)

      assert {:ok, invoice} =
               Invoicing.issue_invoice(draft, %{
                 "number" => " 2026-001 ",
                 "invoice_date" => "2026-11-04"
               })

      assert invoice.status == "issued"
      assert invoice.number == "2026-001"
      assert invoice.invoice_date == ~D[2026-11-04]
      # The due date keeps its 14 days.
      assert invoice.due_date == ~D[2026-11-18]
      assert invoice.letter_tax_id == "Steuernummer: 12/345/67890"

      {:ok, _} =
        Invoicing.update_template(ctx.template, %{"subject" => "Neu {{rechnungsnummer}}"})

      assert Invoicing.letter(Invoicing.get_invoice!(invoice.id)).subject ==
               "Rechnung Nr. 2026-001"

      assert {:error, :not_draft} =
               Invoicing.update_draft(draft, draft_params(ctx.template, ctx.entries))

      assert {:error, :not_draft} = Invoicing.delete_draft(draft)
      assert {:error, :not_draft} = Invoicing.issue_invoice(draft, %{"number" => "2026-002"})
      assert Invoicing.billable_entries(~D[2026-10-01]) == []
    end

    test "rejects blank and duplicate numbers", ctx do
      [first, second, _] = ctx.entries
      one = draft_fixture(ctx.template, [first])
      two = draft_fixture(ctx.template, [second])

      assert {:error, changeset} =
               Invoicing.issue_invoice(one, %{"number" => " ", "invoice_date" => "2026-11-02"})

      assert %{number: ["can't be blank"]} = errors_on(changeset)

      assert {:ok, _} =
               Invoicing.issue_invoice(one, %{"number" => "A-1", "invoice_date" => "2026-11-02"})

      assert {:error, changeset} =
               Invoicing.issue_invoice(two, %{"number" => "A-1", "invoice_date" => "2026-11-02"})

      assert %{number: ["is already used by another invoice"]} = errors_on(changeset)
    end

    test "needs a letter template", ctx do
      draft = draft_fixture(ctx.template, ctx.entries)
      {:ok, _} = Invoicing.delete_template(ctx.template)

      assert {:error, changeset} =
               Invoicing.issue_invoice(Repo.reload(draft), %{
                 "number" => "2026-001",
                 "invoice_date" => "2026-11-02"
               })

      assert %{template_id: [_]} = errors_on(changeset)
    end

    test "warns about sample data and numbers out of sequence", ctx do
      [first, second, _] = ctx.entries
      sample = Invoicing.sample_template() |> Map.from_struct() |> Map.put(:name, "Sample")
      {:ok, sample} = Invoicing.create_template(sample)

      one = draft_fixture(sample, [first])
      assert [warning] = Invoicing.issue_warnings(one, %{"number" => "2026-001"})
      assert warning =~ "sample data"

      {:ok, _} =
        Invoicing.issue_invoice(draft_fixture(ctx.template, [second]), %{
          "number" => "2026-005",
          "invoice_date" => "2026-11-02"
        })

      two = draft_fixture(ctx.template, [Enum.at(ctx.entries, 2)])

      assert [] =
               Invoicing.issue_warnings(two, %{
                 "number" => "2026-006",
                 "invoice_date" => "2026-11-03"
               })

      assert [skipped, earlier] =
               Invoicing.issue_warnings(two, %{
                 "number" => "2026-009",
                 "invoice_date" => "2026-10-30"
               })

      assert skipped =~ "2026-006"
      assert earlier =~ "before invoice 2026-005"
    end

    test "warns about a gap where a letter without due date names it", ctx do
      [first, second, _] = ctx.entries
      body = "{{positionen}}\n\nBitte zahlen Sie {{gesamtbetrag}} bis zum {{faellig_am}}."
      {:ok, template} = Invoicing.update_template(ctx.template, %{"body" => body})
      params = %{"number" => "2026-001", "invoice_date" => "2026-11-02"}

      without = draft_fixture(template, [first], %{"due_date" => ""})
      assert [warning] = Invoicing.issue_warnings(without, params)
      assert warning =~ "{{#faellig_am}} and {{/faellig_am}}"

      assert Invoicing.issue_warnings(draft_fixture(template, [second]), params) == []

      body =
        "{{positionen}}\n\nBitte zahlen Sie {{gesamtbetrag}}{{#faellig_am}} bis zum " <>
          "{{faellig_am}}{{/faellig_am}}."

      {:ok, _template} = Invoicing.update_template(template, %{"body" => body})
      assert Invoicing.issue_warnings(Invoicing.get_invoice!(without.id), params) == []
    end

    test "warns about texts saved before the letter had line limits", ctx do
      draft = draft_fixture(ctx.template, ctx.entries)
      too_long = Enum.map_join(1..7, "\n", &"Zeile #{&1}")
      Repo.update_all(from(i in Invoice, where: i.id == ^draft.id), set: [recipient: too_long])

      assert Invoicing.issue_warnings(Repo.reload(draft), %{}) == [
               "The recipient has 7 lines, the address field has room for 6."
             ]
    end

    test "measures the letter with the number and date of the issue form", ctx do
      footer =
        "Zeile 1\nZeile 2\nZeile 3\nBitte geben Sie bei Zahlung die Rechnungsnummer " <>
          "{{rechnungsnummer}} an: Musterbank · IBAN DE12 3456 7890 1234 5678 90"

      # Fits with the number of the preview.
      {:ok, template} = Invoicing.update_template(ctx.template, %{"footer" => footer})
      draft = draft_fixture(template, ctx.entries)

      assert Invoicing.issue_warnings(draft, %{
               "number" => "2026-001",
               "invoice_date" => "2026-11-02"
             }) == []

      assert Invoicing.issue_warnings(draft, %{
               "number" => "RE-2026-11-0001 Projekt Website-Relaunch",
               "invoice_date" => "2026-11-02"
             }) == [
               "The footer of the template, with its placeholders filled in, takes 5 lines " <>
                 "in the footer, which has room for 4: line 4 is too long for one line."
             ]
    end

    test "warns about characters of the issue form the invoice font does not have", ctx do
      footer = "IBAN: DE12 3456 7890 1234 5678 90 · Verwendungszweck: {{rechnungsnummer}}"
      {:ok, template} = Invoicing.update_template(ctx.template, %{"footer" => footer})
      draft = draft_fixture(template, ctx.entries)

      assert Invoicing.issue_warnings(draft, %{
               "number" => "2026-001 ✓",
               "invoice_date" => "2026-11-02"
             }) == [
               "The invoice number has characters the invoice font does not have: ✓.",
               "The footer of the template, with its placeholders filled in, has characters " <>
                 "the invoice font does not have: ✓."
             ]
    end

    test "the time sheet survives deleting the user", ctx do
      {:ok, entry} = TimeTracking.update_entry(hd(ctx.entries), %{"notes" => "Startseite"})
      draft = draft_fixture(ctx.template, [entry])

      {:ok, invoice} =
        Invoicing.issue_invoice(draft, %{"number" => "1", "invoice_date" => "2026-11-02"})

      {:ok, _} = Accounts.delete_user(ctx.user)

      sheet = Invoicing.letter(Invoicing.get_invoice!(invoice.id)).timesheet

      assert [%{date: "01.10.2026", duration: "4:00", notes: "Startseite", project: "Website"}] =
               sheet.rows
    end
  end

  describe "cancelling" do
    test "keeps the number and frees the entries", ctx do
      draft = draft_fixture(ctx.template, ctx.entries)

      {:ok, invoice} =
        Invoicing.issue_invoice(draft, %{"number" => "2026-001", "invoice_date" => "2026-11-02"})

      assert {:ok, cancelled} = Invoicing.cancel_invoice(invoice)
      assert cancelled.status == "cancelled"
      assert cancelled.number == "2026-001"
      assert {:error, :not_issued} = Invoicing.cancel_invoice(cancelled)

      assert length(Invoicing.billable_entries(~D[2026-10-01])) == 3
      assert {:ok, _} = TimeTracking.update_entry(hd(ctx.entries), %{"notes" => "fixed"})

      # A cancelled number is never suggested again.
      assert Invoicing.suggest_number(~D[2026-11-05]) == "2026-002"
      assert Invoicing.letter(cancelled).watermark == "STORNIERT"
    end
  end

  describe "releasing numbers" do
    test "gives the number of a cancelled invoice to the corrected one", ctx do
      [first, second, _] = ctx.entries
      issued_fixture(ctx.template, [first], "2026-004", "2026-11-02")

      {:ok, cancelled} =
        ctx.template
        |> issued_fixture([second], "2026-005", "2026-11-03")
        |> Invoicing.cancel_invoice()

      # Cancelled, the number stays with the invoice.
      assert Invoicing.suggest_number(~D[2026-11-05]) == "2026-006"
      assert Invoicing.number_used_by("2026-005").id == cancelled.id

      assert {:ok, released} = Invoicing.release_number(cancelled)
      assert released.status == "cancelled"
      assert released.number == "2026-005"
      assert Invoice.number_released?(released)
      assert Invoicing.released_numbers() == ["2026-005"]
      assert Invoicing.number_used_by("2026-005") == nil
      assert Invoicing.last_issued().id == cancelled.id
      assert Invoicing.suggest_number(~D[2026-11-05]) == "2026-005"

      corrected = draft_fixture(ctx.template, [second])
      params = %{"number" => "2026-005", "invoice_date" => "2026-11-05"}
      assert Invoicing.validate_issue(corrected, params).valid?
      assert Invoicing.issue_warnings(corrected, params) == []
      assert {:ok, reissued} = Invoicing.issue_invoice(corrected, params)
      assert reissued.number == "2026-005"

      assert Invoicing.number_used_by("2026-005").id == reissued.id
      assert Invoicing.released_numbers() == []
      assert Invoicing.suggest_number(~D[2026-11-05]) == "2026-006"
      assert {:error, :reused} = Invoicing.undo_number_release(released)

      assert Invoicing.list_invoices()
             |> Enum.filter(&(&1.number == "2026-005"))
             |> Enum.map(& &1.status)
             |> Enum.sort() == ["cancelled", "issued"]

      # Only one invoice can carry a number, even past the checks above.
      assert {:error, changeset} =
               released |> Invoice.undo_number_release_changeset() |> Repo.update()

      assert %{number: ["is used by another invoice again"]} = errors_on(changeset)
    end

    test "is only for cancelled invoices that were never paid", ctx do
      [first, second, third] = ctx.entries
      draft = draft_fixture(ctx.template, [first])
      assert {:error, :not_cancelled} = Invoicing.release_number(draft)

      paid =
        issued_fixture(ctx.template, [second], "2026-001", "2026-11-02", %{
          "paid_on" => "2026-11-03"
        })

      assert {:error, :not_cancelled} = Invoicing.release_number(paid)
      {:ok, paid} = Invoicing.cancel_invoice(paid)
      assert {:error, :paid} = Invoicing.release_number(paid)
      refute Invoice.number_released?(Repo.reload(paid))

      {:ok, unpaid} =
        ctx.template
        |> issued_fixture([third], "2026-002", "2026-11-02")
        |> Invoicing.cancel_invoice()

      assert {:ok, released} = Invoicing.release_number(unpaid)
      assert {:error, :already_released} = Invoicing.release_number(released)
      assert {:error, :not_found} = Invoicing.release_number(%Invoice{id: -1})

      # The database holds to it too.
      for invoice <- [Repo.reload(draft), paid] do
        assert {:error, changeset} =
                 invoice |> Invoice.release_number_changeset() |> Repo.update()

        assert %{number_released_at: [_]} = errors_on(changeset)
      end
    end

    test "can be undone until another invoice carries the number", ctx do
      [first, second, _] = ctx.entries

      {:ok, cancelled} =
        ctx.template
        |> issued_fixture([first], "2026-001", "2026-11-02")
        |> Invoicing.cancel_invoice()

      assert {:error, :not_released} = Invoicing.undo_number_release(cancelled)

      {:ok, released} = Invoicing.release_number(cancelled)
      assert Invoicing.suggest_number(~D[2026-11-05]) == "2026-001"
      assert {:ok, kept} = Invoicing.undo_number_release(released)
      refute Invoice.number_released?(kept)
      assert kept.number == "2026-001"
      assert Invoicing.released_numbers() == []
      assert Invoicing.suggest_number(~D[2026-11-05]) == "2026-002"

      issued = issued_fixture(ctx.template, [second], "2026-002", "2026-11-03")
      assert {:error, :not_cancelled} = Invoicing.undo_number_release(issued)
    end

    test "the number of a cancelled invoice is refused until it is released", ctx do
      [first, second, third] = ctx.entries
      issued_fixture(ctx.template, [first], "2026-001", "2026-11-02")

      {:ok, cancelled} =
        ctx.template
        |> issued_fixture([second], "2026-002", "2026-11-02")
        |> Invoicing.cancel_invoice()

      draft = draft_fixture(ctx.template, [third])

      message =
        "belongs to a cancelled invoice. If the client never received it, " <>
          "release its number on that invoice's page first"

      params = %{"number" => "2026-002", "invoice_date" => "2026-11-04"}
      assert %{number: [^message]} = errors_on(Invoicing.validate_issue(draft, params))
      assert {:error, changeset} = Invoicing.issue_invoice(draft, params)
      assert %{number: [^message]} = errors_on(changeset)

      taken = %{"number" => "2026-001", "invoice_date" => "2026-11-04"}

      assert %{number: ["is already used by another invoice"]} =
               errors_on(Invoicing.validate_issue(draft, taken))

      {:ok, _} = Invoicing.release_number(cancelled)
      assert Invoicing.validate_issue(draft, params).valid?
      assert {:ok, %{number: "2026-002"}} = Invoicing.issue_invoice(draft, params)
    end

    test "without an invoice that kept its number, the first released one is suggested", ctx do
      [first, second, third] = ctx.entries

      # The first invoice in the app continued an earlier numbering.
      {:ok, one} =
        ctx.template
        |> issued_fixture([first], "2026-043", "2026-11-02")
        |> Invoicing.cancel_invoice()

      {:ok, one} = Invoicing.release_number(one)
      assert Invoicing.last_issued().id == one.id
      assert Invoicing.suggest_number(~D[2026-11-05]) == "2026-043"
      # Also for the corrected invoice of a December invoice in January.
      assert Invoicing.suggest_number(~D[2027-01-04]) == "2026-043"

      {:ok, two} =
        ctx.template
        |> issued_fixture([second], "2026-044", "2026-11-03")
        |> Invoicing.cancel_invoice()

      {:ok, _} = Invoicing.release_number(two)
      assert Invoicing.released_numbers() == ["2026-043", "2026-044"]
      assert Invoicing.suggest_number(~D[2026-11-05]) == "2026-043"

      draft = draft_fixture(ctx.template, [third])

      assert ["The suggested number is 2026-043, released by a cancelled invoice."] =
               Invoicing.issue_warnings(draft, %{
                 "number" => "2026-050",
                 "invoice_date" => "2026-11-05"
               })

      assert {:ok, _} =
               Invoicing.issue_invoice(draft, %{
                 "number" => "2026-043",
                 "invoice_date" => "2026-11-05"
               })

      assert Invoicing.suggest_number(~D[2026-11-05]) == "2026-044"
    end

    test "a released number that does not follow the numbering is not suggested", ctx do
      [first, second, third] = ctx.entries
      issued_fixture(ctx.template, [first], "2026-042", "2026-11-10")

      # 2026-044 was a typo for 2026-043, and the date a mistake too.
      {:ok, typo} =
        ctx.template
        |> issued_fixture([second], "2026-044", "2026-11-28")
        |> Invoicing.cancel_invoice()

      {:ok, _} = Invoicing.release_number(typo)
      assert Invoicing.last_issued().id == typo.id
      assert Invoicing.suggest_number(~D[2026-11-30]) == "2026-043"

      draft = draft_fixture(ctx.template, [third])
      warnings = &Invoicing.issue_warnings(draft, %{"number" => &1, "invoice_date" => &2})

      # Neither the released number nor its date count for the numbering.
      assert warnings.("2026-043", "2026-11-18") == []
      assert warnings.("2026-044", "2026-11-18") == []

      assert warnings.("2026-047", "2026-11-05") == [
               "The suggested number after 2026-042 is 2026-043.",
               "The date is before invoice 2026-042 of 2026-11-10."
             ]
    end

    test "a released number that is not the last one is offered, not suggested", ctx do
      [first, second, third] = ctx.entries
      invoice = issued_fixture(ctx.template, [first], "2026-005", "2026-11-02")
      issued_fixture(ctx.template, [second], "2026-006", "2026-11-03")
      {:ok, cancelled} = Invoicing.cancel_invoice(invoice)
      {:ok, _} = Invoicing.release_number(cancelled)

      assert Invoicing.suggest_number(~D[2026-11-05]) == "2026-007"
      assert Invoicing.released_numbers() == ["2026-005"]

      draft = draft_fixture(ctx.template, [third])

      assert [] =
               Invoicing.issue_warnings(draft, %{
                 "number" => "2026-005",
                 "invoice_date" => "2026-11-05"
               })

      assert [skipped] =
               Invoicing.issue_warnings(draft, %{
                 "number" => "2026-009",
                 "invoice_date" => "2026-11-05"
               })

      assert skipped =~ "after 2026-006 is 2026-007"
    end

    test "the annual report marks the released number of a cancelled invoice", ctx do
      [first, second, _] = ctx.entries

      {:ok, cancelled} =
        ctx.template
        |> issued_fixture([first], "2026-001", "2026-11-02")
        |> Invoicing.cancel_invoice()

      {:ok, _} = Invoicing.release_number(cancelled)
      issued_fixture(ctx.template, [first, second], "2026-001", "2026-11-03")

      report = Invoicing.annual_report(2026, "invoice")
      assert [%{number: "2026-001", number_released?: false}] = report.invoices
      assert [%{number: "2026-001", number_released?: true}] = report.cancelled
    end
  end

  describe "payments" do
    test "are recorded on issued invoices, not in the future", ctx do
      today = ~D[2026-11-04]
      draft = draft_fixture(ctx.template, ctx.entries)

      assert {:error, :not_issued} =
               Invoicing.mark_paid(draft, %{"paid_on" => "2026-11-03"}, today)

      {:ok, invoice} =
        Invoicing.issue_invoice(draft, %{"number" => "2026-001", "invoice_date" => "2026-11-02"})

      assert invoice.paid_on == nil
      assert Invoicing.change_payment(invoice, today).changes == %{paid_on: today}

      for {value, message} <- [
            {"2026-11-05", "must not be in the future"},
            {"", "enter the day the payment came in"},
            {"2026-02-30", "is invalid"},
            {"0026-11-03", "is not a valid date"}
          ] do
        assert {:error, changeset} = Invoicing.mark_paid(invoice, %{"paid_on" => value}, today)
        assert errors_on(changeset) == %{paid_on: [message]}
      end

      # A payment in advance may come before the invoice date.
      assert {:ok, paid} = Invoicing.mark_paid(invoice, %{"paid_on" => "2026-10-30"}, today)
      assert paid.paid_on == ~D[2026-10-30]
      assert Invoicing.change_payment(paid, today).changes == %{}

      assert {:ok, paid} = Invoicing.mark_paid(paid, %{"paid_on" => "2026-11-04"}, today)
      assert paid.paid_on == today

      assert {:ok, unpaid} = Invoicing.mark_unpaid(paid)
      assert unpaid.paid_on == nil
      assert Repo.reload(unpaid).paid_on == nil
    end

    test "stay with a cancelled invoice, which can no longer change them", ctx do
      invoice =
        issued_fixture(ctx.template, ctx.entries, "2026-001", "2026-11-02", %{
          "paid_on" => "2026-11-03"
        })

      assert {:ok, cancelled} = Invoicing.cancel_invoice(invoice)
      assert cancelled.paid_on == ~D[2026-11-03]

      assert {:error, :not_issued} =
               Invoicing.mark_paid(cancelled, %{"paid_on" => "2026-11-04"}, ~D[2026-11-04])

      assert {:error, :not_issued} = Invoicing.mark_unpaid(cancelled)

      # A corrected invoice starts without payment.
      params = Invoicing.new_invoice_params(~D[2026-11-04], cancelled)

      assert {:ok, corrected} =
               Invoicing.create_draft(Map.put(params, "entry_ids", ids(ctx.entries)))

      assert corrected.paid_on == nil
    end

    test "cannot be stored for drafts", ctx do
      draft = draft_fixture(ctx.template, ctx.entries)

      assert_raise Postgrex.Error, ~r/invoices_paid_only_when_sent/, fn ->
        Repo.update_all(from(i in Invoice, where: i.id == ^draft.id),
          set: [paid_on: ~D[2026-11-03]]
        )
      end
    end
  end

  describe "annual report" do
    # 2025-007 (material) is dated 2025 and paid in 2026. 2026-001 bills the
    # website, paid in 2026; 2026-002 the app and a licence, not paid yet;
    # 2026-003 was paid and then cancelled. A draft never counts.
    setup ctx do
      [first, second, third] = ctx.entries

      old =
        issued_fixture(ctx.template, [], "2025-007", "2025-12-20", %{
          "manual_items" => manual_items([{"Material", "2", "Stk.", "25"}]),
          "paid_on" => "2026-01-05"
        })

      website =
        issued_fixture(ctx.template, [first, second], "2026-001", "2026-03-02", %{
          "paid_on" => "2026-03-10"
        })

      app =
        issued_fixture(ctx.template, [third], "2026-002", "2026-04-01", %{
          "manual_items" => manual_items([{"Lizenz", "1", "", "100"}])
        })

      {:ok, cancelled} =
        ctx.template
        |> issued_fixture([], "2026-003", "2026-05-01", %{
          "manual_items" => manual_items([{"Beratung", "1", "", "500"}]),
          "paid_on" => "2026-05-15"
        })
        |> Invoicing.cancel_invoice()

      draft_fixture(ctx.template, [], %{
        "manual_items" => manual_items([{"Entwurf", "1", "", "999"}])
      })

      %{old: old, website: website, app: app, cancelled: cancelled}
    end

    test "by payment date counts the invoices paid in the year", ctx do
      report = Invoicing.annual_report(2026, "paid")

      assert numbers(report.invoices) == ["2025-007", "2026-001"]
      assert numbers(report.unpaid) == ["2026-002"]
      assert numbers(report.cancelled) == ["2026-003"]
      assert report.paid_later == []

      assert report.totals.count == 2
      assert Decimal.equal?(report.totals.hours, Decimal.new("5.50"))
      assert Decimal.equal?(report.totals.time_amount, Decimal.new("440.00"))
      assert Decimal.equal?(report.totals.other_amount, Decimal.new("50.00"))
      assert Decimal.equal?(report.totals.gross, Decimal.new("490.00"))
      refute report.vat?

      [old, website] = report.invoices
      assert old.paid_on == ~D[2026-01-05]
      assert [%{kind: "Einzelposten", description: "Material", unit: "Stk."}] = old.items

      assert [%{kind: "Zeit", description: "Website", project: "Website", unit: "Std."}] =
               website.items

      # In 2025 the material was invoiced, but its payment came in 2026.
      report = Invoicing.annual_report(2025, "paid")
      assert report.invoices == []
      assert numbers(report.paid_later) == ["2025-007"]
      assert report.unpaid == []
      assert Decimal.equal?(report.totals.gross, 0)

      assert Invoicing.annual_report(2025, "invoice").invoices |> numbers() == ["2025-007"]
      assert ctx.old.paid_on == ~D[2026-01-05]
    end

    test "by invoice date counts the invoices dated in the year", ctx do
      report = Invoicing.annual_report(2026, "invoice")

      assert numbers(report.invoices) == ["2026-001", "2026-002"]
      assert numbers(report.cancelled) == ["2026-003"]
      assert report.unpaid == [] and report.paid_later == []
      assert Decimal.equal?(report.totals.hours, Decimal.new("6.50"))
      assert Decimal.equal?(report.totals.gross, Decimal.new("620.00"))

      # A payment recorded later moves the invoice on the other basis only.
      {:ok, _} = Invoicing.mark_paid(ctx.app, %{"paid_on" => "2026-11-04"}, ~D[2026-11-04])

      assert numbers(Invoicing.annual_report(2026, "invoice").invoices) ==
               numbers(report.invoices)

      report = Invoicing.annual_report(2026, "paid")
      assert numbers(report.invoices) == ["2025-007", "2026-001", "2026-002"]
      assert report.unpaid == []
    end

    test "offers the years with invoices or payments, this year and the last" do
      assert Invoicing.report_years(~D[2026-11-04]) == [2026, 2025]
      assert Invoicing.report_years(~D[2028-01-02]) == [2028, 2027, 2026, 2025]
      assert Invoicing.report_years(~D[2026-01-02], 2021) == [2026, 2025, 2021]
    end
  end

  describe "invoice numbers" do
    test "keep prefixes with umlauts and other non-ASCII characters" do
      assert Invoicing.next_number("KÜ-2026-007", 2026) == "KÜ-2026-008"
      assert Invoicing.next_number("KÜ-2026-007", 2027) == "KÜ-2027-001"
      assert Invoicing.next_number("№2025-01", 2026) == "№2026-01"
    end

    test "follow the last number and start over in a new year" do
      assert Invoicing.next_number(nil, 2026) == "2026-001"
      assert Invoicing.next_number("2026-007", 2026) == "2026-008"
      assert Invoicing.next_number("2026-099", 2026) == "2026-100"
      assert Invoicing.next_number("2025-042", 2026) == "2026-001"
      assert Invoicing.next_number("RE-2025-0043", 2026) == "RE-2026-0001"
      assert Invoicing.next_number("RE-2026-0043", 2026) == "RE-2026-0044"
      assert Invoicing.next_number("17", 2026) == "18"
      assert Invoicing.next_number("ABC", 2026) == "2026-001"
    end

    test "suggestions skip numbers already used", ctx do
      [first, second, _] = ctx.entries

      {:ok, _} =
        Invoicing.issue_invoice(draft_fixture(ctx.template, [first]), %{
          "number" => "2026-002",
          "invoice_date" => "2026-11-02"
        })

      {:ok, _} =
        Invoicing.issue_invoice(draft_fixture(ctx.template, [second]), %{
          "number" => "2026-001",
          "invoice_date" => "2026-11-02"
        })

      assert Invoicing.suggest_number(~D[2026-11-02]) == "2026-003"
    end
  end

  describe "form values" do
    test "a new invoice can start from an earlier one", ctx do
      params =
        draft_params(ctx.template, ctx.entries, %{
          "rate_mode" => "per_project",
          "rates" => %{to_string(ctx.website.id) => "100", to_string(ctx.app.id) => "50"},
          "descriptions" => %{to_string(ctx.website.id) => "Website-Relaunch"},
          "due_date" => "2026-12-02"
        })

      {:ok, base} = Invoicing.create_draft(params)

      # A newer invoice for another client bills the same project differently.
      later = entry_fixture(ctx.user, "2026-11-03 08:00:00", "2026-11-03 10:00:00", ctx.website)

      draft_fixture(ctx.template, [later], %{
        "month" => "2026-11",
        "recipient" => "Andere AG\nAllee 1\n20095 Hamburg",
        "rate_mode" => "per_project",
        "rates" => %{to_string(ctx.website.id) => "120"},
        "descriptions" => %{to_string(ctx.website.id) => "Wartung"}
      })

      assert Invoicing.new_invoice_params(~D[2026-12-03])["rates"][to_string(ctx.website.id)] ==
               "120"

      new = Invoicing.new_invoice_params(~D[2026-12-03], base)
      assert new["month"] == "2026-11"
      assert new["recipient"] == base.recipient
      assert new["rate_mode"] == "per_project"
      assert new["rates"][to_string(ctx.website.id)] == "100"
      assert new["descriptions"][to_string(ctx.website.id)] == "Website-Relaunch"
      # Same payment term of 30 days.
      assert new["due_date"] == "2027-01-02"

      fresh = Invoicing.new_invoice_params(~D[2026-12-03])
      assert fresh["recipient"] == ""
      assert fresh["tax_mode"] == "small_business"
      assert fresh["period_start"] == "2026-11-01"
      assert fresh["period_end"] == "2026-11-30"
    end

    test "the service period of the form" do
      assert Invoicing.period_params({~D[2026-10-01], ~D[2026-10-31]}) == %{
               "month" => "2026-10",
               "period_start" => "2026-10-01",
               "period_end" => "2026-10-31"
             }

      # Not a whole month, so no month is picked.
      assert Invoicing.period_params({~D[2026-10-01], ~D[2026-10-30]})["month"] == ""
      assert Invoicing.period_params({~D[2026-10-15], ~D[2026-11-14]})["month"] == ""

      period = &Invoicing.parse_period(%{"period_start" => &1, "period_end" => &2})
      assert period.("2026-10-05", "2026-10-05") == {:ok, {~D[2026-10-05], ~D[2026-10-05]}}
      assert period.("2026-10-05", "2026-10-04") == :error
      assert period.("", "2026-10-04") == :error
      assert period.("0026-10-01", "2026-10-04") == :error
    end
  end

  test "templates need sender, tax number and text" do
    assert {:error, changeset} = Invoicing.create_template(%{"name" => "X"})
    assert %{sender: [_], tax_id: [_], body: [_]} = errors_on(changeset)
  end

  test "letterhead and footer of a template must fit their boxes on the letter" do
    lines = fn count -> Enum.map_join(1..count, "\n", &"Zeile #{&1}") end
    long = String.duplicate("Kontoinhaber Max Mustermann ", 6)

    assert {:error, changeset} =
             Invoicing.create_template(%{
               "name" => "Long",
               "sender" => lines.(8),
               "tax_id" => "Steuernummer: 1 " <> long,
               "body" => "Text",
               "footer" => lines.(3) <> "\n" <> long
             })

    assert errors_on(changeset) == %{
             sender: ["has 8 lines, the letterhead has room for 7"],
             tax_id: ["is too long for one line of the footer"],
             footer: [
               "takes 5 lines in the footer, which has room for 4: line 4 is too long for one line"
             ]
           }

    assert {:ok, _template} =
             Invoicing.create_template(%{
               "name" => "Fits",
               "sender" => lines.(7),
               "tax_id" => "Steuernummer: 1",
               "body" => "Text",
               "footer" => "\n" <> lines.(4) <> "\n"
             })
  end

  test "template texts must have only characters the invoice font has" do
    assert {:error, changeset} =
             Invoicing.create_template(%{
               "name" => "Emoji",
               "sender" => "Max Mustermann\nMusterstraße 1\n12345 Musterstadt\n☎ 0123 456789",
               "tax_id" => "Steuernummer: 12/345/67890",
               "body" => "Text",
               "footer" => "IBAN: DE12 3456 7890 1234 5678 90 ✅"
             })

    assert errors_on(changeset) == %{
             sender: ["has characters the invoice font does not have: ☎"],
             footer: ["has characters the invoice font does not have: ✅"]
           }
  end

  test "template texts must fit with their placeholders filled in" do
    assert {:error, changeset} =
             Invoicing.create_template(%{
               "name" => "Placeholders",
               "sender" => "Max Mustermann\nMusterstraße 1\n12345 Musterstadt",
               "tax_id" =>
                 "USt-IdNr.: DE123456789 · Steuernummer: 12/345/67890 · Finanzamt Musterstadt",
               "body" => "Text",
               "footer" =>
                 "Zeile 1\nZeile 2\nZeile 3\n" <>
                   "Inhaber: Max Mustermann · {{steuernummer}} · Gerichtsstand Musterstadt"
             })

    assert errors_on(changeset) == %{
             footer: [
               "takes 5 lines in the footer, which has room for 4: line 4 is too long for one " <>
                 "line with its placeholders filled in as in the preview"
             ]
           }
  end

  test "template blocks must open and close on one line" do
    assert {:error, changeset} =
             Invoicing.create_template(%{
               "name" => "Blocks",
               "sender" => "Max Mustermann\nMusterstraße 1\n12345 Musterstadt",
               "tax_id" => "Steuernummer: 12/345/67890",
               "body" =>
                 "Bitte zahlen Sie{{#faellig_am}} bis zum\n{{faellig_am}}{{/faellig_am}}.",
               "footer" => "{{^ust}}Ohne Umsatzsteuer"
             })

    assert errors_on(changeset) == %{
             body: ["has {{#faellig_am}} in line 1 without {{/faellig_am}} on the same line"],
             footer: ["has {{^ust}} in line 1 without {{/ust}} on the same line"]
           }
  end

  test "template texts with blocks fit without the tags and without a due date" do
    lines = "Zeile 1\nZeile 2\nZeile 3\n"
    bank = "Musterbank · IBAN DE12 3456 7890 1234 5678 90 · BIC MUSTDEFFXXX"

    template = %{
      "sender" => "Max Mustermann\nMusterstraße 1\n12345 Musterstadt",
      "tax_id" => "Steuernummer: 12/345/67890 · USt-IdNr.: DE123456789",
      "body" => "Text"
    }

    # Too long with the tags, which never print.
    footer =
      lines <>
        bank <> "{{#faellig_am}} · Zahlbar bis zum {{faellig_am}} ohne Abzug{{/faellig_am}}"

    assert {:ok, _template} =
             Invoicing.create_template(
               Map.merge(template, %{"name" => "Due", "footer" => footer})
             )

    # Fits with a due date, which leaves the block out, but not without one.
    footer = lines <> bank <> "{{^faellig_am}} · Zahlbar sofort · {{steuernummer}}{{/faellig_am}}"

    assert {:error, changeset} =
             Invoicing.create_template(
               Map.merge(template, %{"name" => "None", "footer" => footer})
             )

    assert errors_on(changeset) == %{
             footer: [
               "takes 5 lines in the footer, which has room for 4: line 4 is too long for one " <>
                 "line with its placeholders filled in as in the preview of an invoice without a due date"
             ]
           }
  end

  test "template texts fit when each way their blocks can print fits" do
    lines = "Zeile 1\nZeile 2\nZeile 3\n"

    template = %{
      "sender" => "Max Mustermann\nMusterstraße 1\n12345 Musterstadt",
      "tax_id" => "Steuernummer: 12/345/67890",
      "body" => "Text"
    }

    # One of the two lines prints, so the footer has 4 lines.
    footer =
      lines <>
        "{{#faellig_am}}Zahlbar bis zum {{faellig_am}} ohne Abzug.{{/faellig_am}}\n" <>
        "{{^faellig_am}}Zahlbar sofort ohne Abzug.{{/faellig_am}}"

    assert {:ok, _template} =
             Invoicing.create_template(Map.merge(template, %{"name" => "A", "footer" => footer}))

    footer = lines <> "Zeile 4\n{{#faellig_am}}Zahlbar bis zum {{faellig_am}}.{{/faellig_am}}"

    assert {:error, changeset} =
             Invoicing.create_template(Map.merge(template, %{"name" => "B", "footer" => footer}))

    assert errors_on(changeset) == %{footer: ["has 5 lines, the footer has room for 4"]}
  end

  test "template texts with VAT blocks must fit on invoices with VAT" do
    assert {:error, changeset} =
             Invoicing.create_template(%{
               "name" => "VAT",
               "sender" => "Max Mustermann\nMusterstraße 1\n12345 Musterstadt",
               "tax_id" =>
                 "USt-IdNr.: DE123456789 · Steuernummer: 12/345/67890 · Finanzamt Musterstadt",
               "body" => "Text",
               "footer" =>
                 "Zeile 1\nZeile 2\nZeile 3\n" <>
                   "Inhaber: Max Mustermann{{#ust}} · {{steuernummer}}{{/ust}} · " <>
                   "Gerichtsstand Musterstadt"
             })

    assert errors_on(changeset) == %{
             footer: [
               "takes 5 lines in the footer, which has room for 4: line 4 is too long for one " <>
                 "line with its placeholders filled in as in the preview of an invoice with VAT"
             ]
           }
  end

  test "the letterhead must give a return address that fits above the recipient" do
    sender =
      Enum.join(
        [
          "Dr. rer. nat. Maximilian Alexander Mustermann-Schmidtbauer, öffentlich bestellter " <>
            "und vereidigter Sachverständiger für Informationstechnologie",
          "Ingenieurbüro für Informationstechnologie, Datenschutz und IT-Sicherheit, " <>
            "Musterstraße 123, Hinterhaus",
          "12345 Musterstadt"
        ],
        "\n"
      )

    assert {:error, changeset} =
             Invoicing.create_template(%{
               "name" => "Long return address",
               "sender" => sender,
               "tax_id" => "Steuernummer: 12/345/67890",
               "body" => "Text"
             })

    assert errors_on(changeset) == %{
             sender: [
               "gives a return address of 5 lines above the recipient, which has room for 4: " <>
                 "shorten the lines with name, street, postcode and city"
             ]
           }
  end

  test "a template saved before the line limits is checked with its next save" do
    template = template_fixture()
    too_long = Enum.map_join(1..8, "\n", &"Zeile #{&1}")

    Repo.update_all(from(t in InvoiceTemplate, where: t.id == ^template.id),
      set: [sender: too_long]
    )

    template = Invoicing.get_template!(template.id)

    assert {:error, changeset} = Invoicing.update_template(template, %{"name" => "Renamed"})
    assert errors_on(changeset) == %{sender: ["has 8 lines, the letterhead has room for 7"]}
  end

  defp items(invoice) do
    Enum.map(invoice.items, fn item ->
      {item.kind, item.position, item.description,
       item.quantity && Decimal.to_string(item.quantity), item.unit,
       Decimal.to_string(item.amount)}
    end)
  end

  defp ids(entries), do: Enum.map(entries, & &1.id)

  defp numbers(rows), do: Enum.map(rows, & &1.number)
end
