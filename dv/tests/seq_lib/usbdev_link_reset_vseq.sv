// USBDEV link reset interrupt verification sequence.
// Verify that a 10 us USB Bus Reset raises the Link Reset
// interrupt in both the interrupt register and physical pin.

class usbdev_link_reset_vseq extends usbdev_base_vseq;

  `uvm_object_utils(usbdev_link_reset_vseq)

  function new(string name = "usbdev_link_reset_vseq");
    super.new(name);
  endfunction

  virtual task body();

    usb_transaction reset_req;
    uvm_reg_data_t intr_state_val;
    bit interrupt_seen;

    localparam int unsigned TIMEOUT_CLKS = 10 * 48;
    localparam int unsigned POLL_CLKS = 128;

    interrupt_seen = 1'b0;

    `uvm_info(get_type_name(),
              "Starting link reset interrupt test", UVM_LOW)

    // Clear and enable the Link Reset interrupt.
    csr_wr(.ptr(ral.intr_state),
           .value(32'h1 << IntrLinkReset));

    csr_wr(.ptr(ral.intr_enable),
           .value(32'h1 << IntrLinkReset));

    // Keep the USB link idle before generating the reset.
    cfg.clk_rst_vif.wait_clks(1000);

    // Generate Bus Reset and monitor the interrupt concurrently.
    fork

      begin : reset_generation

        `uvm_info(get_type_name(),
                  "Sending 10 us USB Bus Reset", UVM_LOW)

        `uvm_do_on_with(reset_req,
                        p_sequencer.usb20_sequencer_h, {
          kind == usb_transaction::USB_ITEM_BUS_RESET;
          reset_us == 10;
        })

      end

      begin : interrupt_monitor

        int unsigned elapsed_clks;

        elapsed_clks = 0;

        while (elapsed_clks < TIMEOUT_CLKS) begin

          cfg.clk_rst_vif.wait_clks(POLL_CLKS);
          elapsed_clks += POLL_CLKS;

          csr_rd(.ptr(ral.intr_state),
                 .value(intr_state_val));

          if (intr_state_val[IntrLinkReset]) begin
            interrupt_seen = 1'b1;

            `uvm_info(get_type_name(),
                      "Link Reset interrupt detected", UVM_LOW)

            break;
          end

        end

      end

    join

    // Verify interrupt register and physical interrupt pin.
    `DV_CHECK_EQ(interrupt_seen, 1'b1,
                 "Link Reset interrupt timeout")

    `DV_CHECK_EQ(cfg.intr_vif.pins[IntrLinkReset], 1'b1,
                 "Link Reset interrupt pin not asserted")

    // Disable and clear interrupts.
    csr_wr(.ptr(ral.intr_enable), .value(0));

    clear_all_interrupts();

    `uvm_info(get_type_name(),
              "Link reset interrupt test completed", UVM_LOW)

  endtask

endclass : usbdev_link_reset_vseq
