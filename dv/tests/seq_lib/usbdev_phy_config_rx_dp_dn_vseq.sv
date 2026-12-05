class usbdev_phy_config_rx_dp_dn_vseq extends usbdev_smoke_vseq;

    `uvm_object_utils(usbdev_phy_config_rx_dp_dn_vseq)

    function new(string name = "usbdev_phy_config_rx_dp_dn_vseq");
        super.new(name);
    endfunction

    virtual task configure_and_connect();
        uvm_hdl_data_t rx_en_val;
        uvm_hdl_data_t rx_d_val;

        // 1. Disconnect the controller before changing PHY configuration
        csr_wr(.ptr(ral.usbctrl.enable), .value(1'b0));

        // 2. Configure PHY to decode directly from D+/D- (disable external differential receiver)
        ral.phy_config.use_diff_rcvr.set(1'b0);
        ral.phy_config.pinflip.set(1'b0);
        ral.phy_config.tx_use_d_se0.set(1'b0);
        csr_wr(.ptr(ral.phy_config), .value(ral.phy_config.get()));

        csr_rd_check(.ptr(ral.phy_config.use_diff_rcvr), .compare_value(1'b0));

        // Ensure agent is in normal (non-flipped) pin orientation
        cfg.m_usb20_agent_cfg.pinflip = 1'b0;

        // 3. Enable endpoint and supply available SETUP/OUT buffers
        csr_wr(.ptr(ral.ep_out_enable[0]),      .value(1'b1 << ep));
        csr_wr(.ptr(ral.ep_in_enable[0]),       .value(1'b1 << ep));
        csr_wr(.ptr(ral.rxenable_setup[0]),     .value(1'b1 << ep));
        csr_wr(.ptr(ral.rxenable_out),       .value(1'b1 << ep));

        csr_wr(.ptr(ral.avsetupbuffer),         .value(setup_buf));
        csr_wr(.ptr(ral.avoutbuffer),           .value(out_buf));

        // 4. Connect the device
        csr_wr(.ptr(ral.usbctrl.enable), .value(1'b1));

        // 5. Wait for the DUT to drive the D+ pullup
        do begin
            cfg.clk_rst_vif.wait_clks(1);
            void'(uvm_hdl_read("tb.dut.usb_dp_pullup_o", pullup_val));
        end while (pullup_val[0] !== 1'b1);

        // 6. Verify the external differential receiver is disabled and its output stays low
        void'(uvm_hdl_read("tb.dut.usb_rx_enable_o", rx_en_val));
        void'(uvm_hdl_read("tb.usb_rx_d", rx_d_val));
        `DV_CHECK_EQ(rx_en_val[0], 1'b0, "usb_rx_enable_o must be 0 when use_diff_rcvr=0")
        `DV_CHECK_EQ(rx_d_val[0], 1'b0, "External differential receiver output must stay 0 when disabled")
        `uvm_info(get_type_name(), "D+/D- single-ended RX mode confirmed (usb_rx_enable_o=0), sending bus reset", UVM_LOW)

        // 7. Host bus reset -> LinkActiveNoSOF
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_BUS_RESET;
        })

        csr_spinwait(.ptr(ral.usbstat.link_state), .exp_data(LinkActiveNoSOF));
    endtask
endclass : usbdev_phy_config_rx_dp_dn_vseq