# frozen_string_literal: true

#  Copyright (c) 2026, Die Mitte Schweiz. This file is part of
#  hitobito_die_mitte and licensed under the Affero General Public License version 3
#  or later. See the COPYING file at the top-level directory or at
#  https://github.com/hitobito/hitobito_die_mitte.

require "spec_helper"
require_relative "../../../lib/scripts/correct_invoice_references"

describe CorrectInvoiceReferences do
  let(:group) { groups(:die_mitte) }
  let(:invoice_run) { Fabricate(:invoice_run, group: group) }
  let(:berner) { people(:thuner) }
  let(:zuercher) { people(:zuercher) }
  let(:leader) { people(:sekretaer) }

  let!(:berner_invoice) { create_invoice(berner) }
  let!(:zuercher_invoice) { create_invoice(zuercher) }
  let!(:leader_invoice) { create_invoice(leader) }

  let(:households) { [[berner_invoice, zuercher_invoice], [leader_invoice]] }

  let(:dir) { Pathname.new(Dir.mktmpdir) }
  let(:csv_path) { dir.join("letters.csv") }
  let(:summary_path) { dir.join("summary.csv") }
  let(:dry_run) { false }

  subject(:script) do
    described_class.new(invoice_run_id: invoice_run.id, csv_path: csv_path,
      summary_path: summary_path, dry_run: dry_run, output: StringIO.new)
  end

  before do
    Message::LetterWithInvoice.create!(
      mailing_list: mailing_lists(:leaders), group: group, invoice_run: invoice_run,
      subject: "Spendenaufruf", body: "Bitte spenden",
      invoice_attributes: {"invoice_items_attributes" => {
        "1" => {"name" => "Spende", "count" => 1, "unit_cost" => 0}
      }}
    )
    File.binwrite(csv_path, export_csv(households))
  end

  after { FileUtils.rm_rf(dir) }

  def create_invoice(person)
    address = if person == leader
      {street: "Bundesgasse", housenumber: "8", zip_code: "3011", town: "Bern"}
    else
      {street: "Hauptstrasse", housenumber: "1", zip_code: "3600", town: "Thun"}
    end
    person.update_columns(address)
    Invoice.create!(title: "Spendenaufruf", group: group, recipient: person,
      creator: leader, invoice_run: invoice_run)
  end

  def export_csv(list)
    Export::Tabular::Messages::LettersWithInvoice.export(:csv, list)
  end

  def scramble(invoice, reference)
    invoice.update_columns(reference: reference,
      esr_number: Invoice::PaymentSlip.format_as_esr(reference))
  end

  def summary
    CSV.read(summary_path, headers: true).map(&:to_h)
  end

  def summary_for(invoice)
    summary.find { |row| row["invoice_id"] == invoice.id.to_s }
  end

  context "with scrambled references in the database" do
    let!(:exported) do
      households.flatten.index_with { |invoice| invoice.slice(:reference, :esr_number) }
    end

    before do
      scramble(berner_invoice, "000000000000000000000000011")
      scramble(zuercher_invoice, "000000000000000000000000022")
    end

    it "restores the reference and esr_number of the household's first person" do
      script.run

      expect(berner_invoice.reload.slice(:reference, :esr_number))
        .to eq(exported[berner_invoice])
    end

    it "restores the reference of housemates and keeps their esr_number for scor references" do
      script.run

      expect(zuercher_invoice.reload.reference).to eq(exported[zuercher_invoice]["reference"])
      expect(zuercher_invoice.esr_number).to eq("00 00000 00000 00000 00000 00022")
      expect(summary_for(zuercher_invoice)["note"]).to eq("esr_number not derivable from csv, kept")
    end

    it "derives the esr_number of housemates from qr references" do
      csv = File.read(csv_path).sub(exported[zuercher_invoice]["reference"],
        "000000000000000000000000077")
      File.write(csv_path, csv)

      script.run

      expect(zuercher_invoice.reload.slice(:reference, :esr_number)).to eq(
        "reference" => "000000000000000000000000077",
        "esr_number" => "00 00000 00000 00000 00000 00077"
      )
    end

    it "logs every person with before, after and status" do
      script.run

      expect(summary.size).to eq(3)
      expect(summary_for(berner_invoice)).to include(
        "csv_line" => "2", "person" => "1", "status" => "changed",
        "first_name" => berner.first_name, "last_name" => berner.last_name,
        "reference_before" => "000000000000000000000000011",
        "reference_after" => exported[berner_invoice]["reference"],
        "esr_number_before" => "00 00000 00000 00000 00000 00011",
        "esr_number_after" => exported[berner_invoice]["esr_number"]
      )
      expect(summary_for(zuercher_invoice)).to include(
        "csv_line" => "2", "person" => "2", "status" => "changed"
      )
      expect(summary_for(leader_invoice)).to include(
        "csv_line" => "3", "status" => "unchanged",
        "reference_before" => exported[leader_invoice]["reference"],
        "reference_after" => exported[leader_invoice]["reference"]
      )
    end

    it "updates the invoices in several batches" do
      stub_const("#{described_class}::UPDATE_BATCH_SIZE", 1)

      script.run

      expect([berner_invoice, zuercher_invoice].map { |invoice| invoice.reload.reference })
        .to eq([berner_invoice, zuercher_invoice].map { |invoice| exported[invoice]["reference"] })
    end

    context "in dry run mode" do
      let(:dry_run) { true }

      it "does not change the database" do
        expect { script.run }
          .not_to change { berner_invoice.reload.reference }
      end

      it "logs the changes it would make" do
        script.run

        expect(summary_for(berner_invoice)).to include(
          "status" => "changed",
          "reference_after" => exported[berner_invoice]["reference"]
        )
      end
    end

    it "matches by recipient even when the address on the invoice is outdated" do
      berner_invoice.update_columns(recipient_street: "Neue Strasse")

      script.run

      expect(berner_invoice.reload.reference).to eq(exported[berner_invoice]["reference"])
    end
  end

  context "with a csv row whose invoice is not in the run" do
    before { leader_invoice.update_columns(invoice_run_id: nil) }

    it "logs it as not found and changes nothing" do
      expect { script.run }.not_to change { leader_invoice.reload.reference }

      expect(summary.find { |row| row["csv_line"] == "3" }).to include(
        "status" => "not_found", "invoice_id" => nil,
        "first_name" => leader.first_name, "last_name" => leader.last_name
      )
    end
  end

  context "with a reference already used by an invoice outside the run" do
    before do
      Invoice.create!(title: "Andere", group: group, recipient: leader, creator: leader)
        .update_columns(reference: "000000000000000000000000033")
      scramble(leader_invoice, "000000000000000000000000033")
      File.binwrite(csv_path, export_csv(households))
      scramble(leader_invoice, "000000000000000000000000044")
    end

    it "logs a conflict and keeps the database value" do
      script.run

      expect(leader_invoice.reload.reference).to eq("000000000000000000000000044")
      expect(summary_for(leader_invoice)).to include("status" => "conflict")
    end
  end

  context "when the result would leave duplicate esr_numbers" do
    before do
      original_esr_number = berner_invoice.esr_number
      File.binwrite(csv_path, export_csv([[berner_invoice]]))
      scramble(berner_invoice, "000000000000000000000000088")
      leader_invoice.update_columns(esr_number: original_esr_number)
    end

    it "rolls back all changes" do
      expect { script.run }.not_to change { berner_invoice.reload.esr_number }

      expect(summary_for(berner_invoice)).to include("status" => "rolled_back")
    end
  end

  context "with duplicate references the script did not create" do
    before do
      2.times do
        Invoice.create!(title: "Andere", group: group, recipient: leader, creator: leader)
          .update_columns(reference: "000000000000000000000000099")
      end
      scramble(berner_invoice, "000000000000000000000000011")
    end

    it "still applies the changes" do
      script.run

      expect(summary_for(berner_invoice)).to include("status" => "changed")
    end
  end

  context "when the result would leave duplicate references within the run" do
    before do
      original = berner_invoice.reference
      File.binwrite(csv_path, export_csv([[berner_invoice]]))
      scramble(berner_invoice, "000000000000000000000000055")
      scramble(leader_invoice, original)
    end

    it "rolls back all changes" do
      expect { script.run }.not_to change { berner_invoice.reload.reference }

      expect(summary_for(berner_invoice)).to include("status" => "rolled_back")
    end
  end

  context "with several invoices for the same person in the run" do
    before { create_invoice(leader) }

    it "logs the row as ambiguous" do
      script.run

      expect(summary.find { |row| row["csv_line"] == "3" }).to include("status" => "ambiguous")
    end
  end

  it "accepts csv files exported in another language" do
    I18n.with_locale(:fr) { File.binwrite(csv_path, export_csv(households)) }
    scramble(leader_invoice, "000000000000000000000000066")

    script.run

    expect(summary_for(leader_invoice)).to include("status" => "changed")
  end
end
