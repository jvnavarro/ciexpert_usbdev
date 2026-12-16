
// Adapted from the OpenTitan USBDEV link resume sequence.
// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0.
// SPDX-License-Identifier: Apache-2.0

// Verify resume signaling from Suspended and PoweredSuspended states.

class usbdev_link_resume_vseq extends usbdev_link_suspend_vseq;

  `uvm_object_utils(usbdev_link_resume_vseq)

  rand int unsigned link_resume_duration_usecs;

  constraint link_resume_duration_usecs_c {
    (link_resume_duration_usecs >= 1_000 &&
     link_resume_duration_usecs <  5_000) ||
    (link_resume_duration_usecs >= 18_000 &&
     link_resume_duration_usecs <  24_000);
  }

  function new(string name = "usbdev_link_resume_vseq");
    super.new(name);
  endfunction

  // Generate USB Resume Signaling.
  virtual task send_resume_signaling(int unsigned duration_us);

    usb_transaction resume_req;

    `uvm_info(get_type_name(),
      $sformatf("Sending Resume Signaling: %0d us", duration_us),
      UVM_LOW)

    `uvm_do_on_with(resume_req,
                    p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_RESUME;
      resume_us == duration_us;
    })

  endtask

  // Poll the link state with a bounded timeout.
  virtual task poll_resume_link_state(
    uvm_reg_data_t expected_state,
    int unsigned timeout_clks
  );

    uvm_reg_data_t link_state;
    int unsigned elapsed_clks;
    int unsigned poll_clks;

    elapsed_clks = 0;

    forever begin

      csr_rd(.ptr(ral.usbstat.link_state),
             .value(link_state));

      if (link_state == expected_state) begin

        `uvm_info(get_type_name(),
          $sformatf("Expected resume link state reached: %0d",
                    expected_state),
          UVM_LOW)

        return;

      end

      if (elapsed_clks >= timeout_clks)
        break;

      poll_clks = timeout_clks - elapsed_clks;

      if (poll_clks > 128)
        poll_clks = 128;

      cfg.clk_rst_vif.wait_clks(poll_clks);

      elapsed_clks += poll_clks;

    end

    `uvm_fatal(get_type_name(),
      $sformatf(
        "Resume state timeout: expected=%0d received=%0d",
        expected_state, link_state))

  endtask

  // Check the interrupt register and physical interrupt pin.
  virtual task check_resume_interrupt();

    uvm_reg_data_t intr_state_val;

    cfg.clk_rst_vif.wait_clks(128);

    csr_rd(.ptr(ral.intr_state),
           .value(intr_state_val));

    `DV_CHECK_EQ(intr_state_val[IntrLinkResume],
                 1'b1,
                 "Link Resume interrupt not asserted")

    `DV_CHECK_EQ(cfg.intr_vif.pins[IntrLinkResume],
                 1'b1,
                 "Link Resume interrupt pin not asserted")

    `uvm_info(get_type_name(),
              "Link Resume interrupt detected", UVM_LOW)

  endtask

  // Check the resume behavior according to the initial link state.
  virtual task check_interrupt(
    uvm_reg_data_t initial_link_state
  );

    uvm_reg_data_t usbctrl_val;

    case (initial_link_state)

      LinkSuspended: begin

        // Resume from a previously active link.
        poll_resume_link_state(LinkResuming, 128);

        `DV_CHECK_EQ(cfg.intr_vif.pins[IntrLinkResume],
                     1'b0,
                     "Resume interrupt asserted prematurely")

        // The interrupt is expected at the end of Resume Signaling.
        poll_resume_link_state(
          LinkActiveNoSOF,
          link_resume_duration_usecs * 48 + 256
        );

        check_resume_interrupt();

      end

      LinkPoweredSuspended: begin

        // Resume from a previously powered link.
        poll_resume_link_state(LinkPowered, 128);

        // The interrupt is expected at the beginning of signaling.
        check_resume_interrupt();

        // Software intervention is required to enter LinkResuming.
        csr_rd(.ptr(ral.usbctrl),
               .value(usbctrl_val));

        usbctrl_val[
          ral.usbctrl.resume_link_active.get_lsb_pos()
        ] = 1'b1;

        csr_wr(.ptr(ral.usbctrl),
               .value(usbctrl_val),
               .predict(1'b1));

        poll_resume_link_state(LinkResuming, 128);

      end

      default: begin

        `uvm_fatal(get_type_name(),
          $sformatf("Unexpected initial link state: %0d",
                    initial_link_state))

      end

    endcase

  endtask

  virtual task body();

    uvm_reg_data_t initial_link_state;

    // Randomize the inherited suspend scenario and resume duration.
    if (!this.randomize(
          gen_traffic,
          gen_disconnect_not_suspended,
          gen_reset_not_suspended,
          gen_reset_suspended,
          link_bus_reset_usecs,
          link_rst_suspend_clks,
          link_resume_duration_usecs)) begin

      `uvm_fatal(get_type_name(),
                 "Link Resume randomization failed")

    end

    `uvm_info(get_type_name(),
              "Starting link resume test", UVM_LOW)

    // Reuse the Link Suspend verification sequence.
    run_and_suspend();

    // Identify the suspended state before generating Resume Signaling.
    csr_rd(.ptr(ral.usbstat.link_state),
           .value(initial_link_state));

    if (!(initial_link_state inside {
          LinkSuspended, LinkPoweredSuspended})) begin

      `uvm_fatal(get_type_name(),
        $sformatf("DUT is not suspended: state=%0d",
                  initial_link_state))

    end

    `uvm_info(get_type_name(),
      $sformatf("Initial suspended state=%0d Resume duration=%0d us",
                initial_link_state,
                link_resume_duration_usecs),
      UVM_LOW)

    // Clear and enable the Link Resume interrupt.
    csr_wr(.ptr(ral.intr_state),
           .value(32'h1 << IntrLinkResume));

    csr_wr(.ptr(ral.intr_enable),
           .value(32'h1 << IntrLinkResume));

    `DV_CHECK_EQ(cfg.intr_vif.pins[IntrLinkResume],
                 1'b0,
                 "Link Resume interrupt should not be asserted")

    // Generate Resume Signaling and verify the DUT concurrently.
    fork

      begin : resume_generation

        send_resume_signaling(link_resume_duration_usecs);

      end

      begin : resume_verification

        check_interrupt(initial_link_state);

      end

    join

    // The link must return to ActiveNoSOF.
    wait_for_link_state(LinkActiveNoSOF, 4);

    // Disable and clear the Link Resume interrupt.
    csr_wr(.ptr(ral.intr_enable), .value(0));

    csr_wr(.ptr(ral.intr_state),
           .value(32'h1 << IntrLinkResume));

    // Disconnect the USB device.
    set_usb_connection(1'b0);

    wait_for_link_state(LinkDisconnected, 4);

    vif.drive_vbus = 1'b0;

    `uvm_info(get_type_name(),
              "Link resume test completed", UVM_LOW)

  endtask

endclass : usbdev_link_resume_vseq

